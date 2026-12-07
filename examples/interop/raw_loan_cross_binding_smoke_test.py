#!/usr/bin/env python3
"""raw-loan cross-binding interoperability smoke test: builds all four
raw-loan ports (zig, c, cpp, java), then runs a representative subset of
(publisher, subscriber) pairs over real UDP DDS discovery -- not the full
4x3=12-pair mesh hello_world_cross_binding_smoke_test.py runs.

Unlike waitset's equivalent lighter subset, raw-loan's wire content *is*
what's under test here: every published sample is hand-serialized by the
publisher's own binding directly into a loan_raw()-borrowed buffer, and
every received sample is hand-deserialized by the subscriber's own binding
directly out of a take_raw()-loaned buffer -- neither side goes through
the generated typed DataWriter.write()/DataReader.take() wrapper at all
(see docs/design/raw-loan-reference-app.md). So this matrix exercises each
binding's own raw-loan CDR encode path against every other binding's
raw-loan decode path, not just process-level compatibility.

A pair only counts as passing if both sides actually printed their real
completion markers, not just that both processes exited 0 -- see
hello_world_cross_binding_smoke_test.py's comment for why that distinction
matters. The subscriber's own strict ordering check (sequence 0..4, in
order) already rejects the publisher's deliberately-cancelled sequence=-1
sample if it ever leaked through -- this test doesn't need a separate
assertion for that, just checking for the real completion marker is enough.

Usage: ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./raw_loan_cross_binding_smoke_test.py
"""
from __future__ import annotations

import os
import shutil
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from _common import (
    LiveProcess,
    REPO_ROOT,
    executable_path,
    java_cmd,
    print_fail,
    python_cmd,
    require_tool,
    run_build,
    run_env,
    zig_build_cmd,
    zzdds_zig_out,
)

# Dedicated domain, distinct from every other smoke test's own domain (see
# hello_world_cross_binding_smoke_test.py's matching comment) so this can't
# cross-talk with anything else that might be running nearby.
DOMAIN = "17"
# Comfortably above the worst-case internal deadline chain (10s reader-ready
# + 5 quick loan-publishes + 1 cancel + 15s drain) -- see
# docs/design/raw-loan-reference-app.md.
PROC_TIMEOUT_S = 30

ZIG_DIR = REPO_ROOT / "zig" / "raw-loan"
C_DIR = REPO_ROOT / "c" / "raw-loan"
CPP_DIR = REPO_ROOT / "cpp" / "raw-loan"
JAVA_DIR = REPO_ROOT / "java" / "raw-loan"
JAVA_CP = JAVA_DIR / "build" / "classes"
PYTHON_DIR = REPO_ROOT / "python" / "raw-loan"
RUST_DIR = REPO_ROOT / "rust" / "raw-loan"

LANGS = ("zig", "c", "cpp", "java", "python", "rust")

# Self-test per language, plus a representative cross-binding cycle covering
# every language as both publisher and subscriber at least once -- see the
# module docstring for why this matrix is pulling real wire-format weight,
# unlike waitset's equivalent lighter subset.
PAIRS = [
    ("zig", "zig"),
    ("c", "c"),
    ("cpp", "cpp"),
    ("java", "java"),
    ("python", "python"),
    ("rust", "rust"),
    ("zig", "java"),
    ("java", "python"),
    ("python", "rust"),
    ("rust", "cpp"),
    ("cpp", "c"),
    ("c", "zig"),
]


def build_all(zig_out: Path) -> bool:
    print("== Building zig/raw-loan ==")
    zig_out_dir = ZIG_DIR / "zig-out"
    zig_out_dir.mkdir(parents=True, exist_ok=True)
    if not run_build(zig_build_cmd(), cwd=ZIG_DIR, log_path=zig_out_dir / "build.log"):
        print(f"FAIL: zig/raw-loan build -- see {zig_out_dir}/build.log", file=sys.stderr)
        return False

    for dir_, name in ((C_DIR, "c/raw-loan"), (CPP_DIR, "cpp/raw-loan")):
        print(f"== Building {name} ==")
        build_dir = dir_ / "build"
        if build_dir.exists():
            shutil.rmtree(build_dir)
        build_dir.mkdir(parents=True)
        log_path = build_dir / "cmake.log"
        if not run_build(["cmake", f"-DCMAKE_PREFIX_PATH={zig_out}", "-B", str(build_dir), "-S", str(dir_)], cwd=dir_, log_path=log_path):
            print(f"FAIL: {name} build -- see {log_path}", file=sys.stderr)
            return False
        if not run_build(["cmake", "--build", str(build_dir), "--config", "Debug"], cwd=dir_, log_path=log_path):
            print(f"FAIL: {name} build -- see {log_path}", file=sys.stderr)
            return False

    print("== Building java/raw-loan ==")
    build_log_dir = JAVA_DIR / "build"
    build_log_dir.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["ZZDDS_ZIG_OUT"] = str(zig_out)
    if not run_build([sys.executable, str(JAVA_DIR / "build.py")], cwd=JAVA_DIR, log_path=build_log_dir / "build.log", env=env):
        print(f"FAIL: java/raw-loan build -- see {build_log_dir}/build.log", file=sys.stderr)
        return False

    print("== Building python/raw-loan ==")
    py_log_dir = PYTHON_DIR / "build"
    py_log_dir.mkdir(parents=True, exist_ok=True)
    if not run_build([sys.executable, str(PYTHON_DIR / "build.py")], cwd=PYTHON_DIR, log_path=py_log_dir / "build.log", env=env):
        print(f"FAIL: python/raw-loan build -- see {py_log_dir}/build.log", file=sys.stderr)
        return False

    print("== Building rust/raw-loan ==")
    rs_log_dir = RUST_DIR / "build"
    rs_log_dir.mkdir(parents=True, exist_ok=True)
    if not run_build([sys.executable, str(RUST_DIR / "build.py")], cwd=RUST_DIR, log_path=rs_log_dir / "build.log", env=env):
        print(f"FAIL: rust/raw-loan build -- see {rs_log_dir}/build.log", file=sys.stderr)
        return False

    for bin_ in (
        executable_path(ZIG_DIR / "zig-out" / "bin" / "raw_loan_pub"),
        executable_path(ZIG_DIR / "zig-out" / "bin" / "raw_loan_sub"),
        executable_path(C_DIR / "build" / "raw_loan_pub"),
        executable_path(C_DIR / "build" / "raw_loan_sub"),
        executable_path(CPP_DIR / "build" / "raw_loan_pub"),
        executable_path(CPP_DIR / "build" / "raw_loan_sub"),
        executable_path(RUST_DIR / "build" / "raw_loan_pub"),
        executable_path(RUST_DIR / "build" / "raw_loan_sub"),
    ):
        if not bin_.is_file():
            print(f"FAIL: expected binary not found: {bin_}", file=sys.stderr)
            return False
    if not JAVA_CP.is_dir():
        print(f"FAIL: expected Java classes dir not found: {JAVA_CP}", file=sys.stderr)
        return False
    return True


def pub_cmd(lang: str, zig_out: Path) -> list[str]:
    return {
        "zig": [str(executable_path(ZIG_DIR / "zig-out" / "bin" / "raw_loan_pub"))],
        "c": [str(executable_path(C_DIR / "build" / "raw_loan_pub"))],
        "cpp": [str(executable_path(CPP_DIR / "build" / "raw_loan_pub"))],
        "java": java_cmd(zig_out, JAVA_CP, "Publisher"),
        "python": python_cmd(PYTHON_DIR / "publisher.py"),
        "rust": [str(executable_path(RUST_DIR / "build" / "raw_loan_pub"))],
    }[lang]


def sub_cmd(lang: str, zig_out: Path) -> list[str]:
    return {
        "zig": [str(executable_path(ZIG_DIR / "zig-out" / "bin" / "raw_loan_sub"))],
        "c": [str(executable_path(C_DIR / "build" / "raw_loan_sub"))],
        "cpp": [str(executable_path(CPP_DIR / "build" / "raw_loan_sub"))],
        "java": java_cmd(zig_out, JAVA_CP, "Subscriber"),
        "python": python_cmd(PYTHON_DIR / "subscriber.py"),
        "rust": [str(executable_path(RUST_DIR / "build" / "raw_loan_sub"))],
    }[lang]


def run_pair(pub_lang: str, sub_lang: str, zig_out: Path) -> bool:
    label = f"{pub_lang} pub -> {sub_lang} sub"
    env = run_env(zig_out)
    logdir = REPO_ROOT / "interop" / ".smoke-logs" / f"raw-loan-{pub_lang}-{sub_lang}"

    sub = LiveProcess(sub_cmd(sub_lang, zig_out) + ["-d", DOMAIN], env=env, log_path=logdir / "sub.log")
    time.sleep(1)
    pub = LiveProcess(pub_cmd(pub_lang, zig_out) + ["-d", DOMAIN], env=env, log_path=logdir / "pub.log")

    pub.wait(PROC_TIMEOUT_S)
    pub_rc = pub.stop()
    sub.wait(PROC_TIMEOUT_S)
    sub_rc = sub.stop()

    ok = pub_rc == 0 and sub_rc == 0
    ok = ok and "Publisher: done." in pub.log_text()
    ok = ok and "Publisher: cancelling loan for sequence=-1 (never published)" in pub.log_text()
    ok = ok and "Subscriber: received all 5 samples in order." in sub.log_text()
    # The subscriber's own strict ordering check already rejects sequence=-1
    # if it ever leaked through (see the module docstring) -- this is a
    # belt-and-suspenders check on the log content itself, not a substitute
    # for that internal assertion.
    ok = ok and "sequence=-1" not in sub.log_text()

    if ok:
        print(f"OK: {label}")
        return True
    print_fail(label, f"pub_rc={pub_rc} sub_rc={sub_rc}", ("publisher", pub), ("subscriber", sub))
    return False


def main() -> int:
    for tool in ("zig", "cmake", "java"):
        if not require_tool(tool):
            return 1
    zig_out = zzdds_zig_out()

    if not build_all(zig_out):
        return 1

    failed = False
    for pub_lang, sub_lang in PAIRS:
        if not run_pair(pub_lang, sub_lang, zig_out):
            failed = True

    if failed:
        print("FAIL: raw-loan cross-binding smoke test", file=sys.stderr)
        return 1
    print(f"OK: all {len(PAIRS)} raw-loan cross-binding pairs ({', '.join(LANGS)}) interoperate.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
