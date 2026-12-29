#!/usr/bin/env python3
"""Verify a prebuilt zzdds C/C++ library bundle is consumable after relocation.

`release.yml`'s `package-libs` job builds an install tree, renames it, and tars
it up. That job only checks the *contents* of the tree it just built, in place.
This script closes the gap: it takes the finished tarball, extracts it into a
fresh directory unrelated to the build tree, and confirms a downstream C/C++
project can actually consume it from there. `ci.yml`'s `release-bundle` job
runs it too, on Linux and macOS, so a pull request that breaks the bundle fails
before the next release does.

Steps:

  1. Structural completeness -- every file `find_package(ZZDDS)` / pkg-config /
     the C++ "three-artifact" build path needs is present (a superset of
     `package-libs`' inline check: also `src/*.cpp`, `zzdds_c.h`,
     `zidl_allocator.h`), and no static `zidl_cdr` library: libzzdds
     carries zidl-cdr's C API, and a second copy would mean a second
     allocator.
  2. Relocatability -- `zzdds.pc` and `zzdds-config.cmake` derive their prefix
     from their own location, with no absolute build path baked in.
  3. The bundled `bin/zidl` finds and runs its sibling `zidl-gen-zzdds` plugin.
     The broker runs and prints the same example configuration the SDK ships.
  4. `find_package(ZZDDS)` resolves from the relocated prefix and its imported
     targets are usable -- `test/release-bundle/cmake_consumer` (fast, no
     codegen) then the real `examples/<lang>/hello_world` downstream CMake
     projects (`--example-langs`, default `c,cpp`), compiled and linked against
     the bundle.
  5. The linked binaries actually run -- a hello_world publisher/subscriber
     pair exchanges its 10 samples (loads `libzzdds` from the relocated prefix:
     catches broken rpath / install-name).
  6. pkg-config -- `pkg-config --cflags --libs zzdds` from the relocated prefix
     compiles, links and runs `test/release-bundle/consumer.c`. Skipped on
     Windows, and where pkg-config or a C compiler is missing unless
     `--require-pkg-config` is given.

`--configure-only` stops after step 4's `cmake` *configure* of the small
consumer (no compiler, no run, no examples). It is a local-debugging aid for a
host without a usable C/C++ toolchain; `release.yml` does not use it.

On Windows the DLL is `bin/zzdds.dll` (found at run time through PATH: there is
no rpath) with its import library `lib/zzdds.lib`, and CMake's default Visual
Studio generator puts executables under `<build>/Debug/`.
"""

from __future__ import annotations

import argparse
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[1]


def log(msg: str) -> None:
    print(f"[verify-bundle] {msg}", flush=True)


def fail(msg: str) -> "NoReturn":  # type: ignore[name-defined]
    print(f"::error::verify_release_bundle: {msg}" if os.environ.get("GITHUB_ACTIONS") else f"FAIL: {msg}",
          file=sys.stderr, flush=True)
    raise SystemExit(1)


def run(cmd: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None,
        timeout: float | None = None, capture: bool = False) -> subprocess.CompletedProcess:
    log(f"$ {' '.join(cmd)}" + (f"   (cwd={cwd})" if cwd else ""))
    return subprocess.run(
        cmd, cwd=cwd, env=env, timeout=timeout,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.STDOUT if capture else None,
        text=True,
    )


def runtime_env(prefix: Path) -> dict[str, str]:
    """Environment for running a binary linked against the bundle's libzzdds.
    Linux/macOS find it in lib/ via LD_LIBRARY_PATH/DYLD_LIBRARY_PATH; Windows
    has no rpath and resolves the DLL (installed to bin/) through PATH."""
    env = dict(os.environ)
    for var, d in (("LD_LIBRARY_PATH", "lib"), ("DYLD_LIBRARY_PATH", "lib"), ("PATH", "bin")):
        if var == "PATH" and sys.platform != "win32":
            continue
        env[var] = str(prefix / d) + (os.pathsep + env[var] if env.get(var) else "")
    return env


def find_exe(build_dir: Path, name: str) -> str:
    """A CMake-built executable: directly in build_dir for single-config
    generators (Makefiles, Ninja), under <config>/ for multi-config ones (the
    Visual Studio generator, CMake's default on Windows, builds Debug)."""
    for d in (build_dir, build_dir / "Debug", build_dir / "Release"):
        for cand in (d / name, d / f"{name}.exe"):
            if cand.is_file():
                return str(cand)
    fail(f"{name} not found under {build_dir}")


# ── step 1: structure ───────────────────────────────────────────────────────

def find_prefix(extract_root: Path) -> Path:
    entries = [p for p in extract_root.iterdir() if p.is_dir()]
    if len(entries) != 1:
        fail(f"expected exactly one top-level directory in the bundle, found: {[p.name for p in entries]}")
    return entries[0]


def check_structure(prefix: Path) -> None:
    required = [
        "include/dcps.h", "include/zzdds.h", "include/zzdds_c.h",
        "include/zidl_cdr.h", "include/zidl_allocator.h",
        "include/dcps.hpp", "include/dcps_impl.hpp",
        "include/zzdds.hpp", "include/zzdds_impl.hpp",
        "include/zidl_external.hpp",
        "lib/pkgconfig/zzdds.pc",
        "lib/cmake/ZZDDS/zzdds-config.cmake",
        "src/dcps_impl.cpp", "src/zzdds_impl.cpp",
        "share/zzdds/broker.example.toml",
    ]
    missing = [rel for rel in required if not (prefix / rel).is_file()]
    if missing:
        fail("bundle is missing required files:\n  " + "\n  ".join(missing))

    suffix = ".exe" if sys.platform == "win32" else ""
    for tool in ("zidl", "zidl-gen-zzdds", "zzdds-broker"):
        if not (prefix / "bin" / (tool + suffix)).is_file():
            fail(f"bundle has no bin/{tool}{suffix}")

    stale = [rel for rel in ("lib/libzidl_cdr.a", "lib/zidl_cdr.lib") if (prefix / rel).is_file()]
    if stale:
        fail("bundle ships a static zidl_cdr library, a second copy of the zidl-cdr libzzdds already exports: "
             + ", ".join(stale))

    shared = ["lib/libzzdds.so", "lib/libzzdds.dylib", "bin/zzdds.dll", "lib/zzdds.dll"]
    if not any((prefix / rel).is_file() for rel in shared):
        fail("bundle has no dynamic libzzdds (looked for: " + ", ".join(shared) + ")")

    # Zig 0.16 incorrectly puts its Mach-O linker-synthesized ___dso_handle in
    # a dylib's export trie. Apple ld-prime may then bind a C++ consumer's
    # image-local reference to the dylib and fail with "target
    # '___dso_handle' does not have address". The macOS packaging workaround
    # must keep that implementation symbol private.
    dylib = prefix / "lib/libzzdds.dylib"
    if sys.platform == "darwin" and dylib.is_file():
        proc = run(["nm", "-gjU", str(dylib)], capture=True, timeout=60)
        if proc.returncode != 0:
            fail(f"could not inspect exports from {dylib}:\n{proc.stdout}")
        if "___dso_handle" in proc.stdout.splitlines():
            fail("lib/libzzdds.dylib incorrectly exports ___dso_handle")

    log("structure: all required files present")


def check_relocatable(prefix: Path) -> None:
    pc = (prefix / "lib/pkgconfig/zzdds.pc").read_text()
    prefix_lines = [ln for ln in pc.splitlines() if ln.startswith("prefix=")]
    if not prefix_lines or not prefix_lines[0].startswith("prefix=${pcfiledir}"):
        fail(f"zzdds.pc prefix= is not ${{pcfiledir}}-relative: {prefix_lines}")

    cmake_cfg = (prefix / "lib/cmake/ZZDDS/zzdds-config.cmake").read_text()
    if "CMAKE_CURRENT_LIST_FILE" not in cmake_cfg:
        fail("zzdds-config.cmake does not derive its prefix from CMAKE_CURRENT_LIST_FILE")

    # No absolute build-time path may survive into the shipped metadata.
    needles = ["runner/work", "/home/", "/Users/", "\\Users\\", "zig-out"]
    for rel in ("lib/pkgconfig/zzdds.pc", "lib/cmake/ZZDDS/zzdds-config.cmake"):
        text = (prefix / rel).read_text()
        hits = [n for n in needles if n in text]
        if hits:
            fail(f"{rel} contains a baked-in absolute build path (matched {hits}) -- bundle is not relocatable")

    log("relocatable: pkg-config + CMake metadata derive prefix from their own location")


# ── step 3: bundled zidl runs ───────────────────────────────────────────────

def check_plugin(zidl: Path) -> None:
    """Exercise sibling discovery without a fallback plugin on the host PATH."""
    with tempfile.TemporaryDirectory(prefix="zzdds plugin ") as temp:
        work = Path(temp)
        idl = work / "probe.idl"
        idl.write_text("struct Probe { @key long id; };\n", encoding="utf-8")
        env = _clean_python_env()
        env["PATH"] = temp
        proc = run([str(zidl.resolve()), "-b", "python", "--plugin", "zzdds", "-o", temp, str(idl)],
                   cwd=work, env=env, capture=True, timeout=60)
        companion = work / "probe_zzdds.py"
        if (proc.returncode or not companion.is_file()
                or "class ProbeTypeSupport:" not in companion.read_text(encoding="utf-8")):
            fail(f"{zidl} failed to generate Python topic support with --plugin zzdds:\n{proc.stdout}")


def check_zidl_runs(prefix: Path) -> None:
    zidl = prefix / "bin" / ("zidl.exe" if (prefix / "bin/zidl.exe").is_file() else "zidl")
    proc = run([str(zidl), "--version"], capture=True, timeout=60)
    if proc.returncode != 0:
        fail(f"bundled `{zidl.name} --version` exited {proc.returncode}:\n{proc.stdout}")
    check_plugin(zidl)
    log(f"zidl: bundled generator runs -- {proc.stdout.strip()}")


def check_broker(prefix: Path) -> None:
    broker = prefix / "bin" / ("zzdds-broker.exe" if sys.platform == "win32" else "zzdds-broker")
    example = (prefix / "share/zzdds/broker.example.toml").read_text(encoding="utf-8").strip()
    proc = run([str(broker.resolve()), "--help"], cwd=prefix, capture=True, timeout=15)
    if proc.returncode or "Usage: zzdds-broker --config FILE" not in proc.stdout:
        fail(f"bundled broker --help exited {proc.returncode}:\n{proc.stdout}")
    if not example or proc.stdout.partition("Example TOML:")[2].strip() != example:
        fail("bundled broker help differs from share/zzdds/broker.example.toml")
    log("broker: executable runs and example configuration matches")


# ── step 4/5: CMake consumers ───────────────────────────────────────────────

def cmake_configure(src: Path, build: Path, prefix: Path, extra: list[str] | None = None) -> None:
    extra_args = list(extra or [])
    if (
        sys.platform == "win32"
        and platform.machine().lower() in ("arm64", "aarch64")
        and "CMAKE_GENERATOR" not in os.environ
        and "-A" not in extra_args
    ):
        extra_args.extend(["-A", "ARM64"])
    proc = run(
        ["cmake", "-S", str(src), "-B", str(build), f"-DCMAKE_PREFIX_PATH={prefix}", *extra_args],
        capture=True, timeout=600,
    )
    if proc.returncode != 0:
        fail(f"cmake configure of {src} failed:\n{proc.stdout}")


def cmake_build(build: Path) -> None:
    proc = run(["cmake", "--build", str(build), "--parallel"], capture=True, timeout=1200)
    if proc.returncode != 0:
        fail(f"cmake build in {build} failed:\n{proc.stdout}")


def run_hello_world_pair(build_dir: Path, prefix: Path, domain: int) -> None:
    """Start the hello_world sub + pub built in build_dir, on `domain`, and
    require both to exit 0 with their success markers. The pair is designed
    for a clean handshake shutdown (see the example sources), so this does
    not need a settle timer -- just a generous ceiling."""
    env = runtime_env(prefix)
    sub = subprocess.Popen([find_exe(build_dir, "hello_world_sub"), "--domain", str(domain)],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env)
    time.sleep(0.5)
    pub = subprocess.Popen([find_exe(build_dir, "hello_world_pub"), "--domain", str(domain)],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env)

    deadline = time.monotonic() + 60
    outs: dict[str, str] = {}
    for name, proc in (("pub", pub), ("sub", sub)):
        remaining = max(1.0, deadline - time.monotonic())
        try:
            outs[name], _ = proc.communicate(timeout=remaining)
        except subprocess.TimeoutExpired:
            proc.kill()
            outs[name], _ = proc.communicate()
            fail(f"hello_world {name} (domain {domain}) did not exit within the deadline:\n{outs[name]}")

    markers = {"pub": "Publisher: done.", "sub": "Subscriber: received all 10 samples in order."}
    for name, proc in (("pub", pub), ("sub", sub)):
        if proc.returncode != 0:
            fail(f"hello_world {name} (domain {domain}) exited {proc.returncode}:\n{outs[name]}")
        if markers[name] not in outs[name]:
            fail(f"hello_world {name} (domain {domain}) missing success marker {markers[name]!r}:\n{outs[name]}")
    log(f"hello_world pair (domain {domain}): pub + sub exchanged 10 samples and exited cleanly")


# ── step 6: pkg-config ──────────────────────────────────────────────────────

def check_pkgconfig(prefix: Path, work: Path, required: bool) -> None:
    if sys.platform == "win32":
        log("pkg-config: not exercised on Windows (zzdds.pc targets Unix toolchains) -- skipping")
        return

    def skip(why: str) -> None:
        if required:
            fail(f"pkg-config: {why}, and --require-pkg-config is set")
        log(f"pkg-config: {why} -- skipping (CMake path already covered)")

    if not shutil.which("pkg-config"):
        return skip("not installed on this runner")
    cc = os.environ.get("CC") or shutil.which("cc") or shutil.which("gcc") or shutil.which("clang")
    if not cc:
        return skip("no C compiler found")

    env = dict(os.environ)
    env["PKG_CONFIG_PATH"] = str(prefix / "lib/pkgconfig") + (
        os.pathsep + env["PKG_CONFIG_PATH"] if env.get("PKG_CONFIG_PATH") else "")

    def pc(*args: str) -> str:
        proc = subprocess.run(["pkg-config", *args, "zzdds"], env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if proc.returncode != 0:
            fail(f"pkg-config {' '.join(args)} zzdds failed:\n{proc.stdout}")
        return proc.stdout.strip()

    version = pc("--modversion")
    cflags = pc("--cflags").split()
    libs = pc("--libs").split()
    log(f"pkg-config: zzdds {version}; cflags={cflags}; libs={libs}")

    out_bin = work / "pkgconfig_consumer"
    src = REPO_ROOT / "test/release-bundle/consumer.c"
    proc = run([cc, str(src), *cflags, *libs, "-o", str(out_bin)], capture=True, timeout=300)
    if proc.returncode != 0:
        fail(f"compiling consumer.c with pkg-config flags failed:\n{proc.stdout}")

    proc = subprocess.run([str(out_bin)], env=runtime_env(prefix), text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
    if proc.returncode != 0:
        fail(f"pkg-config consumer binary exited {proc.returncode}:\n{proc.stdout}")
    log(f"pkg-config: consumer binary ran -- {proc.stdout.strip()}")


def _check_relocatable_rpath(binary: Path, required_linux: list[str], required_macos: list[str]) -> None:
    if sys.platform.startswith("linux") and shutil.which("readelf"):
        proc = run(["readelf", "-d", str(binary)], capture=True, timeout=60)
        if proc.returncode != 0:
            fail(f"could not inspect RUNPATH of {binary}:\n{proc.stdout}")
        rpath_entries: list[str] = []
        for ln in proc.stdout.splitlines():
            if "(RUNPATH)" in ln or "(RPATH)" in ln:
                lb = ln.find("[")
                rb = ln.rfind("]")
                if lb != -1 and rb > lb:
                    rpath_entries.extend(ln[lb + 1 : rb].split(":"))
        for req in required_linux:
            if req not in rpath_entries:
                fail(f"{binary} RUNPATH missing required entry {req!r} (got {rpath_entries!r})")
        bad_rpath = [e for e in rpath_entries if not e.startswith("$ORIGIN")]
        if bad_rpath:
            fail(f"{binary} RUNPATH contains non-relocatable build path entries: {bad_rpath!r}")
    elif sys.platform == "darwin" and shutil.which("otool"):
        proc = run(["otool", "-l", str(binary)], capture=True, timeout=60)
        if proc.returncode != 0:
            fail(f"could not inspect LC_RPATH of {binary}:\n{proc.stdout}")
        rpaths: list[str] = []
        lines = proc.stdout.splitlines()
        for idx, ln in enumerate(lines):
            if "cmd LC_RPATH" in ln:
                for sub in lines[idx + 1 : idx + 6]:
                    s = sub.strip()
                    if s.startswith("path "):
                        rpaths.append(s.split()[1])
                        break
        for req in required_macos:
            if req not in rpaths:
                fail(f"{binary} LC_RPATH missing required entry {req!r} (got {rpaths!r})")
        bad_rpath = [e for e in rpaths if not e.startswith("@loader_path")]
        if bad_rpath:
            fail(f"{binary} LC_RPATH contains non-relocatable build path entries: {bad_rpath!r}")


def _extract_bundle(bundle: Path, extract_root: Path) -> None:
    if bundle.suffix.lower() == ".zip":
        root_resolved = extract_root.resolve()
        with zipfile.ZipFile(bundle) as zf:
            for info in zf.infolist():
                dest = (extract_root / info.filename).resolve()
                if dest != root_resolved and root_resolved not in dest.parents:
                    fail(f"zip member escapes extraction directory: {info.filename!r}")
                if info.is_dir():
                    dest.mkdir(parents=True, exist_ok=True)
                    continue
                dest.parent.mkdir(parents=True, exist_ok=True)
                with zf.open(info, "r") as src, open(dest, "wb") as dst:
                    shutil.copyfileobj(src, dst)
                mode = (info.external_attr >> 16) & 0o777
                if mode and sys.platform != "win32":
                    os.chmod(dest, mode)
    else:
        with tarfile.open(bundle) as tf:
            if sys.version_info >= (3, 12):
                tf.extractall(extract_root, filter="data")
            else:
                tf.extractall(extract_root)  # noqa: S202 -- our own release artifact


def check_java(prefix: Path, examples: Path, work: Path, skip_run: bool, domain: int) -> None:
    java_root = prefix / "java/io/zzdds"
    for path in [java_root / "dcps/Dcps.java", java_root / "ext/Zzdds.java",
                 java_root / "runtime/ZzddsRuntime.java"]:
        if not path.is_file():
            fail(f"Java SDK source missing: {path}")
    jni_candidates = [prefix / rel for rel in
                      ("lib/libzzdds_jni.so", "lib/libzzdds_jni.dylib", "bin/zzdds_jni.dll", "lib/zzdds_jni.dll")]
    jni_lib = next((p for p in jni_candidates if p.is_file()), None)
    if jni_lib is None:
        fail("Java SDK has no JNI library")
    _check_relocatable_rpath(jni_lib, ["$ORIGIN"], ["@loader_path"])

    zzdds_jar = prefix / "share/java/zzdds.jar"
    if not zzdds_jar.is_file():
        fail(f"Java SDK prebuilt jar missing: {zzdds_jar}")
    zidl_cdr_jar = prefix / "share/java/zidl-cdr-java.jar"
    if "io.zidl.cdr" in (java_root / "dcps/Dcps.java").read_text(encoding="utf-8"):
        if not zidl_cdr_jar.is_file():
            fail("Java SDK codecs require share/java/zidl-cdr-java.jar")

    env = os.environ.copy()
    env["ZZDDS_ZIG_OUT"] = str(prefix.resolve())
    env.pop("ZIDL_EXECUTABLE", None)
    env.pop("ZIDL_CDR_JAR", None)
    example = examples / "java/hello_world"
    build = subprocess.run([sys.executable, str(example / "build.py")], env=env, timeout=300)
    if build.returncode:
        fail("Java hello_world did not compile against the relocated SDK")
    if not skip_run:
        result = subprocess.run([sys.executable, str(example / "run.py"), "-d", str(domain)], env=env, timeout=90)
        if result.returncode:
            fail("Java hello_world failed against the relocated SDK")

    # Verify share/java/zzdds.jar compiles hello_world directly (no raw SDK sources)
    # and loads libzzdds_jni + libzzdds without LD_LIBRARY_PATH / DYLD_LIBRARY_PATH.
    jar_work = work / "java_jar_hello_world"
    shutil.copytree(example, jar_work, ignore=shutil.ignore_patterns("build", "__pycache__"))
    gen_dir = jar_work / "build" / "gen"
    cls_dir = jar_work / "build" / "classes"
    gen_dir.mkdir(parents=True, exist_ok=True)
    cls_dir.mkdir(parents=True, exist_ok=True)
    zidl = prefix / "bin" / ("zidl.exe" if (prefix / "bin/zidl.exe").is_file() else "zidl")
    gen = run(
        [str(zidl), "-b", "java", "--plugin", "zzdds", "--java-import-package", "DDS=io.zzdds.dcps",
         "-o", str(gen_dir), str(jar_work / "idl/hello_world.idl")],
        capture=True,
        timeout=120,
    )
    if gen.returncode != 0:
        fail(f"relocated zidl failed to generate Java hello_world:\n{gen.stdout}")
    cp_entries = [str(zzdds_jar)]
    if zidl_cdr_jar.is_file():
        cp_entries.append(str(zidl_cdr_jar))
    jar_cp = os.pathsep.join(cp_entries)
    java_srcs = sorted(gen_dir.glob("*.java")) + [jar_work / "Publisher.java", jar_work / "Subscriber.java"]
    comp = run(["javac", "-cp", jar_cp, "-d", str(cls_dir), *(str(s) for s in java_srcs)], capture=True, timeout=180)
    if comp.returncode != 0:
        fail(f"compiling Java hello_world against share/java/zzdds.jar failed:\n{comp.stdout}")

    jni_dir = jni_lib.parent
    run_cp = os.pathsep.join([str(cls_dir), *cp_entries])
    clean_env = os.environ.copy()
    clean_env.pop("LD_LIBRARY_PATH", None)
    clean_env.pop("DYLD_LIBRARY_PATH", None)
    if sys.platform == "win32":
        clean_env["PATH"] = str(jni_dir) + os.pathsep + clean_env.get("PATH", "")
    # Verify JNI loads cleanly via -Djava.library.path alone (proving $ORIGIN / @loader_path).
    smoke_src = jar_work / "JarSmoke.java"
    smoke_src.write_text(
        "import io.zzdds.ext.Zzdds;\n"
        "public final class JarSmoke {\n"
        "  public static void main(String[] args) {\n"
        "    Zzdds.zzdds.DomainParticipantFactory f = Zzdds.zzdds.DomainParticipantFactory.create();\n"
        "    if (f == null) throw new AssertionError(\"factory null\");\n"
        "    if (f.destroy() != 0) throw new AssertionError(\"destroy failed\");\n"
        "  }\n"
        "}\n",
        encoding="utf-8",
    )
    comp_smoke = run(["javac", "-cp", jar_cp, "-d", str(cls_dir), str(smoke_src)], capture=True, timeout=60)
    if comp_smoke.returncode != 0:
        fail(f"compiling JarSmoke against share/java/zzdds.jar failed:\n{comp_smoke.stdout}")
    smoke_run = subprocess.run(
        ["java", "--enable-native-access=ALL-UNNAMED", f"-Djava.library.path={jni_dir}", "-cp", run_cp, "JarSmoke"],
        env=clean_env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=60,
    )
    if smoke_run.returncode != 0:
        fail(f"JarSmoke against share/java/zzdds.jar failed:\n{smoke_run.stdout}")
    log("Java SDK: relocated generator, sources, prebuilt zzdds.jar, codec classpath and JNI checked")


def _clean_python_env(extra_pythonpath: list[Path] | None = None) -> dict[str, str]:
    """Build an environment stripped of build-tree and loader overrides so
    relocated RPATH / @loader_path / os.add_dll_directory are genuinely exercised."""
    env = os.environ.copy()
    for var in ("PYTHONPATH", "ZZDDS_ZIG_OUT", "ZIDL_EXECUTABLE", "LD_LIBRARY_PATH", "DYLD_LIBRARY_PATH"):
        env.pop(var, None)
    if extra_pythonpath:
        env["PYTHONPATH"] = os.pathsep.join(str(p) for p in extra_pythonpath)
    return env


def _run_python_hello_world_pair(
    py_exe: str,
    example_dir: Path,
    env: dict[str, str],
    domain: int,
    label: str,
) -> None:
    sub = subprocess.Popen(
        [py_exe, str(example_dir / "subscriber.py"), "--domain", str(domain)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        env=env,
    )
    pub: subprocess.Popen[str] | None = None
    try:
        time.sleep(0.5)
        pub = subprocess.Popen(
            [py_exe, str(example_dir / "publisher.py"), "--domain", str(domain)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            env=env,
        )
        deadline = time.monotonic() + 60
        outs: dict[str, str] = {}
        for name, proc in (("pub", pub), ("sub", sub)):
            remaining = max(1.0, deadline - time.monotonic())
            try:
                outs[name], _ = proc.communicate(timeout=remaining)
            except subprocess.TimeoutExpired:
                proc.kill()
                outs[name], _ = proc.communicate()
                fail(f"{label} hello_world {name} (domain {domain}) timed out:\n{outs[name]}")
        markers = {"pub": "Publisher: done.", "sub": "Subscriber: received all 10 samples in order."}
        for name, proc in (("pub", pub), ("sub", sub)):
            if proc.returncode != 0:
                fail(f"{label} hello_world {name} (domain {domain}) exited {proc.returncode}:\n{outs[name]}")
            if markers[name] not in outs[name]:
                fail(f"{label} hello_world {name} (domain {domain}) missing marker {markers[name]!r}:\n{outs[name]}")
    finally:
        for proc in (pub, sub):
            if proc is not None and proc.poll() is None:
                proc.kill()
                try:
                    proc.communicate(timeout=5)
                except subprocess.TimeoutExpired:
                    pass
    log(f"{label}: hello_world pair (domain {domain}) exchanged 10 samples and exited cleanly")


def _verify_python_import_and_factory(py_exe: str, env: dict[str, str], expected_root: Path, label: str) -> None:
    code = (
        "import pathlib, zzdds, zidl_cdr\n"
        "from zzdds import DDS, ext, runtime\n"
        "pkg = pathlib.Path(zzdds.__file__).resolve()\n"
        "print(f'zzdds={pkg}')\n"
        "f = ext.DomainParticipantFactory.create()\n"
        "assert f is not None, 'DomainParticipantFactory.create() returned None'\n"
        "assert f.destroy() == DDS.RETCODE_OK, 'factory.destroy() failed'\n"
    )
    proc = subprocess.run(
        [py_exe, "-c", code],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=60,
    )
    if proc.returncode != 0:
        fail(f"{label}: Python import/factory smoke check failed:\n{proc.stdout}")
    out_line = next((ln for ln in proc.stdout.splitlines() if ln.startswith("zzdds=")), "")
    loaded_path = Path(out_line.split("=", 1)[1]).resolve() if out_line else None
    if loaded_path is None or expected_root.resolve() not in loaded_path.parents:
        fail(f"{label}: expected zzdds to load from {expected_root}, got {loaded_path!r}\n{proc.stdout}")


def check_python(prefix: Path, examples: Path, work: Path, skip_run: bool, domain: int) -> None:
    py_root = prefix / "python"
    required = [
        "zzdds/__init__.py",
        "zzdds/dcps.py",
        "zzdds/zzdds.py",
        "zzdds/runtime.py",
        "zzdds/py.typed",
        "zzdds/_zzdds_py.pyi",
        "zzdds/_zidl_cli.py",
        "zidl_cdr/__init__.py",
        "zidl_cdr/py.typed",
    ]
    missing = [rel for rel in required if not (py_root / rel).is_file()]
    if missing:
        fail("Python SDK missing required files:\n  " + "\n  ".join(missing))

    ext_candidates = [py_root / "zzdds/_zzdds_py.abi3.so", py_root / "zzdds/_zzdds_py.pyd"]
    ext = next((p for p in ext_candidates if p.is_file()), None)
    if ext is None:
        fail("Python SDK has no compiled _zzdds_py abi3 extension")

    _check_relocatable_rpath(ext, ["$ORIGIN", "$ORIGIN/../../lib"], ["@loader_path", "@loader_path/../../lib"])

    env = _clean_python_env([py_root])
    _verify_python_import_and_factory(sys.executable, env, py_root, "Python SDK")

    example_copy = work / "python_hello_world"
    shutil.copytree(examples / "python/hello_world", example_copy, ignore=shutil.ignore_patterns("build", "__pycache__"))
    gen_dir = example_copy / "build" / "gen"
    gen_dir.mkdir(parents=True, exist_ok=True)
    zidl = prefix / "bin" / ("zidl.exe" if (prefix / "bin/zidl.exe").is_file() else "zidl")
    proc = run(
        [str(zidl), "-b", "python", "--plugin", "zzdds", "-o", str(gen_dir), str(example_copy / "idl/hello_world.idl")],
        capture=True,
        timeout=120,
    )
    if proc.returncode != 0:
        fail(f"relocated zidl failed to generate Python hello_world:\n{proc.stdout}")

    gen_check = subprocess.run(
        [sys.executable, "-c", "from hello_world_zzdds import HelloWorldDataWriter"],
        env=_clean_python_env([py_root, gen_dir]),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=60,
    )
    if gen_check.returncode != 0:
        fail(f"generated Python hello_world module failed to import:\n{gen_check.stdout}")

    if not skip_run:
        _run_python_hello_world_pair(sys.executable, example_copy, env, domain, "Python SDK")
    else:
        log("Python SDK: --skip-example-run set; import, factory, and codegen checked")


def check_wheel(wheel_path: Path, examples: Path, work: Path, skip_run: bool, domain: int) -> None:
    if not wheel_path.is_file():
        fail(f"wheel not found: {wheel_path}")

    venv_dir = work / "wheel_venv"
    venv_proc = run([sys.executable, "-m", "venv", str(venv_dir)], capture=True, timeout=120)
    use_host_pip = False
    if venv_proc.returncode != 0:
        # Debian/Ubuntu minimal installs may omit ensurepip while still having system pip.
        shutil.rmtree(venv_dir, ignore_errors=True)
        venv_proc = run([sys.executable, "-m", "venv", "--without-pip", str(venv_dir)], capture=True, timeout=120)
        if venv_proc.returncode != 0:
            fail(f"could not create verification venv:\n{venv_proc.stdout}")
        use_host_pip = True

    bin_dir = venv_dir / ("Scripts" if sys.platform == "win32" else "bin")
    venv_python = bin_dir / ("python.exe" if sys.platform == "win32" else "python")
    if use_host_pip:
        install_cmd = [
            sys.executable, "-m", "pip", "install",
            "--python", str(venv_python),
            "--no-deps", "--no-index", "--force-reinstall",
            str(wheel_path.resolve()),
        ]
    else:
        install_cmd = [
            str(venv_python), "-m", "pip", "install",
            "--no-deps", "--no-index", "--force-reinstall",
            str(wheel_path.resolve()),
        ]
    inst = run(install_cmd, capture=True, timeout=180)
    if inst.returncode != 0:
        fail(f"pip install of {wheel_path.name} failed:\n{inst.stdout}")

    env = _clean_python_env()
    _verify_python_import_and_factory(str(venv_python), env, venv_dir, f"wheel ({wheel_path.name})")

    zidl_cli = bin_dir / ("zidl.exe" if sys.platform == "win32" else "zidl")
    if not zidl_cli.is_file():
        fail(f"wheel did not install zidl console script at {zidl_cli}")
    ver = run([str(zidl_cli), "--version"], capture=True, timeout=60)
    if ver.returncode != 0:
        fail(f"wheel zidl --version exited {ver.returncode}:\n{ver.stdout}")

    check_plugin(zidl_cli)

    example_copy = work / "wheel_hello_world"
    shutil.copytree(examples / "python/hello_world", example_copy, ignore=shutil.ignore_patterns("build", "__pycache__"))
    gen_dir = example_copy / "build" / "gen"
    gen_dir.mkdir(parents=True, exist_ok=True)
    gen = run(
        [str(zidl_cli), "-b", "python", "--plugin", "zzdds", "-o", str(gen_dir), str(example_copy / "idl/hello_world.idl")],
        capture=True,
        timeout=120,
    )
    if gen.returncode != 0:
        fail(f"wheel zidl failed to generate hello_world:\n{gen.stdout}")

    gen_check = subprocess.run(
        [str(venv_python), "-c", "from hello_world_zzdds import HelloWorldDataWriter"],
        env=_clean_python_env([gen_dir]),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=60,
    )
    if gen_check.returncode != 0:
        fail(f"wheel generated hello_world failed to import:\n{gen_check.stdout}")

    if not skip_run:
        _run_python_hello_world_pair(str(venv_python), example_copy, env, domain, f"wheel ({wheel_path.name})")
    else:
        log(f"wheel ({wheel_path.name}): --skip-example-run set; install, import, factory, and zidl CLI checked")


def check_rust(prefix: Path, examples: Path, work: Path, skip_run: bool, domain: int) -> None:
    rs_root = prefix / "rust"
    required = [
        "zidl-cdr/Cargo.toml",
        "zidl-cdr/src/lib.rs",
        "zzdds/Cargo.toml",
        "zzdds/build.rs",
        "zzdds/src/lib.rs",
        "zzdds/src/runtime.rs",
        "zzdds/src/dcps.rs",
        "zzdds/src/ext_gen.rs",
    ]
    for rel in required:
        if not (rs_root / rel).is_file():
            fail(f"Rust SDK missing expected file: rust/{rel}")

    example_copy = work / "rust_hello_world"
    shutil.copytree(examples / "rust/hello_world", example_copy, ignore=shutil.ignore_patterns("build"))
    build_dir = example_copy / "build"
    gen_dir = build_dir / "gen"
    gen_dir.mkdir(parents=True, exist_ok=True)
    zidl = prefix / "bin" / ("zidl.exe" if (prefix / "bin/zidl.exe").is_file() else "zidl")
    proc = run(
        [str(zidl), "-b", "rust", "--plugin", "zzdds", "-o", str(gen_dir), str(example_copy / "idl/hello_world.idl")],
        capture=True,
        timeout=120,
    )
    if proc.returncode != 0:
        fail(f"relocated zidl failed to generate Rust hello_world:\n{proc.stdout}")

    rlib_dir = work / "rust_rlibs"
    rlib_dir.mkdir(parents=True, exist_ok=True)
    cdr_rlib = rlib_dir / "libzidl_cdr.rlib"
    zzdds_rlib = rlib_dir / "libzzdds_rs.rlib"
    p_cdr = run(
        [
            "rustc", "--edition", "2021", "--crate-type", "rlib", "--crate-name", "zidl_cdr",
            "--cfg", 'feature="std"', str(rs_root / "zidl-cdr/src/lib.rs"), "-o", str(cdr_rlib),
        ],
        capture=True,
        timeout=120,
    )
    if p_cdr.returncode != 0:
        fail(f"relocated zidl-cdr compile failed:\n{p_cdr.stdout}")
    p_zz = run(
        [
            "rustc", "--edition", "2021", "--crate-type", "rlib", "--crate-name", "zzdds",
            str(rs_root / "zzdds/src/lib.rs"), f"--extern=zidl_cdr={cdr_rlib}", "-o", str(zzdds_rlib),
        ],
        capture=True,
        timeout=120,
    )
    if p_zz.returncode != 0:
        fail(f"relocated zzdds Rust crate compile failed:\n{p_zz.stdout}")

    lib_dir = (prefix / "lib").resolve()
    for bin_name, src_rel in (("hello_world_pub", "src/publisher.rs"), ("hello_world_sub", "src/subscriber.rs")):
        out_bin = build_dir / (bin_name + (".exe" if sys.platform == "win32" else ""))
        cmd = [
            "rustc", "--edition", "2021", str(example_copy / src_rel),
            "-L", f"dependency={rlib_dir}",
            f"--extern=zidl_cdr={cdr_rlib}",
            f"--extern=zzdds={zzdds_rlib}",
            "-L", f"native={lib_dir}", "-l", "zzdds",
        ]
        if sys.platform == "win32":
            # Native config parsing inside libzzdds needs more than MSVC's default 1 MiB stack.
            cmd.extend(["-C", "link-arg=/STACK:8388608"])
        else:
            cmd.extend(["-C", f"link-arg=-Wl,-rpath,{lib_dir}"])
        cmd.extend(["-o", str(out_bin)])
        pb = run(cmd, capture=True, timeout=120)
        if pb.returncode != 0:
            fail(f"relocated Rust {bin_name} compile failed:\n{pb.stdout}")

    if not skip_run:
        run_hello_world_pair(build_dir, prefix, domain)
        log(f"Rust SDK: relocated hello_world pair (domain {domain}) exchanged 10 samples and exited cleanly")
    else:
        log("Rust SDK: --skip-example-run set; structure, crate compile, codegen, and hello_world link checked")

    # Build and run a minimal Cargo path-dependency consumer to exercise the
    # shipped rust/zzdds/Cargo.toml, rust/zzdds/build.rs, and rust/zidl-cdr/Cargo.toml.
    cargo = shutil.which("cargo")
    if not cargo:
        fail("cargo not found in PATH — cannot verify shipped Rust Cargo.toml/build.rs")
    cargo_dir = work / "rust_cargo_consumer"
    (cargo_dir / "src").mkdir(parents=True, exist_ok=True)
    zzdds_crate_path = (rs_root / "zzdds").resolve().as_posix()
    zidl_cdr_crate_path = (rs_root / "zidl-cdr").resolve().as_posix()
    # A path alone accepts a stale crate version. Require Cargo to resolve
    # the same release as the installed SDK, excluding the Zig toolchain tag.
    pc = (prefix / "lib/pkgconfig/zzdds.pc").read_text(encoding="utf-8")
    version = re.search(r"^Version:[ \t]*(\S+)", pc, re.MULTILINE)
    if not version:
        fail("missing SDK version in zzdds.pc")
    crate_version = re.sub(r"-zig\.[0-9A-Za-z.]+(?=-dev$|$)", "", version.group(1))
    (cargo_dir / "Cargo.toml").write_text(
        '[package]\n'
        'name = "zzdds-bundle-cargo-smoke"\n'
        'version = "0.1.0"\n'
        'edition = "2021"\n'
        '\n'
        '[dependencies]\n'
        f'zidl-cdr = {{ path = "{zidl_cdr_crate_path}" }}\n'
        f'zzdds = {{ path = "{zzdds_crate_path}", version = "={crate_version}" }}\n',
        encoding="utf-8",
    )
    (cargo_dir / "src" / "main.rs").write_text(
        'use zidl_cdr::{ByteOrder, CdrWriter, Extensibility, XcdrVersion};\n'
        'use zzdds::{ext, DDS};\n'
        '\n'
        'fn main() {\n'
        '    let mut w = CdrWriter::new(XcdrVersion::Xcdr1, ByteOrder::Little);\n'
        '    w.write_encap(Extensibility::Final).unwrap();\n'
        '    w.write_i32(42).unwrap();\n'
        '    assert_eq!(w.into_bytes().len(), 8);\n'
        '    let factory = ext::DomainParticipantFactory::create().expect("factory");\n'
        '    assert_eq!(factory.destroy(), DDS::RETCODE_OK);\n'
        '    println!("ok: cargo consumer linked against relocated zzdds crate");\n'
        '}\n',
        encoding="utf-8",
    )
    cargo_target = work / "rust_cargo_target"
    cargo_env = runtime_env(prefix)
    cargo_env["CARGO_TARGET_DIR"] = str(cargo_target)
    if sys.platform == "win32":
        prev = cargo_env.get("RUSTFLAGS", "").strip()
        cargo_env["RUSTFLAGS"] = f"{prev} -C link-arg=/STACK:8388608".strip()
    pc = subprocess.run(
        [cargo, "build", "--offline", "--manifest-path", str(cargo_dir / "Cargo.toml")],
        env=cargo_env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=180,
    )
    if pc.returncode != 0:
        fail(f"relocated Cargo consumer build failed:\n{pc.stdout}")
    cargo_bin = cargo_target / "debug" / ("zzdds-bundle-cargo-smoke.exe" if sys.platform == "win32" else "zzdds-bundle-cargo-smoke")
    if not cargo_bin.is_file():
        fail(f"relocated Cargo consumer binary not found at {cargo_bin}")
    pr = subprocess.run(
        [str(cargo_bin)],
        env=cargo_env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=60,
    )
    if pr.returncode != 0:
        fail(f"relocated Cargo consumer binary exited {pr.returncode}:\n{pr.stdout}")
    log(f"Rust SDK (Cargo): {pr.stdout.strip()}")


# ── driver ─────────────────────────────────────────────────────────────────

def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bundle", required=True, type=Path, help="path to the zzdds-<version>-<platform>.{tar.gz,zip} bundle")
    ap.add_argument("--examples-dir", type=Path, default=REPO_ROOT / "examples",
                    help="path to the folded-in examples/ tree (default: <repo>/examples)")
    ap.add_argument("--configure-only", action="store_true",
                    help="stop after cmake-configuring the small consumer (no compiler / no run / "
                         "no examples). Local-debugging aid for a host without a C/C++ toolchain; "
                         "not used by release.yml")
    ap.add_argument("--skip-example-run", action="store_true",
                    help="build examples/{c,cpp}/hello_world against the bundle but do not run the "
                         "pub/sub pair (link coverage only; use where live UDP DDS discovery is flaky, "
                         "e.g. hosted macOS runners -- cmake_consumer still runs and loads libzzdds)")
    ap.add_argument("--example-langs", default="c,cpp",
                    help="comma-separated hello_world ports to build against the bundle "
                         "(default 'c,cpp'; the useful narrower value is 'c').")
    ap.add_argument("--with-java", action="store_true", help="compile/run Java hello_world using the relocated Java SDK (JDK required)")
    ap.add_argument("--with-python", action="store_true", help="verify relocated Python SDK (structure, import, codegen, and hello_world)")
    ap.add_argument("--with-rust", action="store_true", help="verify relocated Rust SDK (structure, crate build, codegen, and hello_world)")
    ap.add_argument("--wheel", type=Path, default=None, help="path to a built zzdds .whl to install and verify in a clean venv")
    ap.add_argument("--require-pkg-config", action="store_true",
                    help="fail, rather than skip the pkg-config check, where pkg-config or a C compiler "
                         "is missing (it is always skipped on Windows)")
    ap.add_argument("--work", type=Path, default=None, help="working directory (default: a fresh temp dir)")
    ap.add_argument("--keep", action="store_true", help="do not delete the working directory on exit")
    ap.add_argument("--domain-base", type=int, default=58,
                    help="base DDS domain for the hello_world pairs (uses base and base+1)")
    args = ap.parse_args()

    if not args.bundle.is_file():
        fail(f"bundle not found: {args.bundle}")

    work = args.work or Path(tempfile.mkdtemp(prefix="zzdds-verify-bundle-"))
    work.mkdir(parents=True, exist_ok=True)
    extract_root = work / "extracted"
    extract_root.mkdir(exist_ok=True)
    log(f"working directory: {work}")

    try:
        log(f"extracting {args.bundle.name} -> {extract_root}")
        _extract_bundle(args.bundle, extract_root)
        prefix = find_prefix(extract_root)
        log(f"bundle prefix: {prefix}")

        check_structure(prefix)
        check_relocatable(prefix)
        check_zidl_runs(prefix)
        check_broker(prefix)

        cc_build = work / "cmake_consumer_build"
        cmake_configure(REPO_ROOT / "test/release-bundle/cmake_consumer", cc_build, prefix)
        if args.configure_only:
            log("--configure-only: stopping after the CMake consumer configure step")
            log("PASS")
            return 0
        cmake_build(cc_build)
        proc = subprocess.run([find_exe(cc_build, "zzdds_bundle_cmake_consumer")],
                              text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60,
                              env=runtime_env(prefix))
        if proc.returncode != 0:
            fail(f"cmake_consumer binary exited {proc.returncode}:\n{proc.stdout}")
        log(f"cmake_consumer: ran -- {proc.stdout.strip()}")

        langs = [s.strip() for s in args.example_langs.split(",") if s.strip()]
        if bad := [l for l in langs if l not in ("c", "cpp")]:
            fail(f"--example-langs: unknown {bad} (want c and/or cpp)")
        for i, name in enumerate(langs):
            example = args.examples_dir / name / "hello_world"
            if not (example / "CMakeLists.txt").is_file():
                fail(f"example project not found: {example}")
            build = work / f"hello_world_{name}_build"
            cmake_configure(example, build, prefix)
            cmake_build(build)
            if args.skip_example_run:
                log(f"hello_world ({name}): built against the bundle; --skip-example-run set, not running the pair")
            else:
                run_hello_world_pair(build, prefix, args.domain_base + i)

        if args.with_java:
            check_java(prefix, args.examples_dir, work, args.skip_example_run, args.domain_base + 2)

        if args.with_python:
            check_python(prefix, args.examples_dir, work, args.skip_example_run, args.domain_base + 3)

        if args.with_rust:
            check_rust(prefix, args.examples_dir, work, args.skip_example_run, args.domain_base + 5)

        if args.wheel is not None:
            check_wheel(args.wheel, args.examples_dir, work, args.skip_example_run, args.domain_base + 4)

        check_pkgconfig(prefix, work, args.require_pkg_config)

        log("PASS")
        return 0
    finally:
        if args.keep:
            log(f"--keep: left working directory in place at {work}")
        else:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
