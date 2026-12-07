#!/usr/bin/env python3
"""shmem-payloads cross-binding integration test: builds all six
shmem-payloads ports (zig, c, cpp, java, python, rust), then runs them as
processes on this host with shared memory and payloads by reference enabled
(docs/design/shmem-payload-segments.md), each run in its own directory whose
zzdds.toml turns them on, with a short lease so a killed participant's
matches end quickly.

Each frame is 256 KiB, its byte i being (seq + i) % 251, and every reader
checks every byte: a reference resolved to the wrong chunk, offset or
generation shows. Four cases:

- reliable: the usual 5-self + 5-cross-cycle pairs, 20 frames each;
- best-effort: a cycle of 5 pairs;
- a reader killed while it holds frames: a publisher writes 60 frames over
  6 s; a "--hold 5" reader reads 5 without taking them and is killed; a
  "--late" reader then joins and takes at least 10, the last among them. The
  publisher must carry on, and finish once the killed reader's lease ends;
- a writer killed while its reader holds its frames: an "--outlive" reader
  reads all 20 without taking them, the "--hang" publisher is killed, and
  once the writer is unmatched the reader takes the 20 and checks them
  again, from the dead writer's segment.

A reference that can't be had falls back to inline and leaves the data the
same, so only the Zig ports, which read their participant's counters (a
test-only peek at zzdds internals), assert that frames went by reference,
and that a killed reader's accounting was reset ("--expect-reset", which the
other publishers ignore). Every case puts a Zig port on the side that
reports at least once.

Usage: ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./shmem_payloads_cross_binding_test.py
"""
from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "examples"))
from _common import (
    LiveProcess,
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

SUITE_ROOT = Path(__file__).resolve().parents[1]

# Dedicated domain, distinct from every examples/interop/*.py and
# integration-tests/interop/*.py smoke test's own domain (9-26 are taken).
DOMAIN = "27"
PROC_TIMEOUT_S = 90
FRAMES = 20
KILL_FRAMES = 60

ZIG_DIR = SUITE_ROOT / "zig" / "shmem-payloads"
C_DIR = SUITE_ROOT / "c" / "shmem-payloads"
CPP_DIR = SUITE_ROOT / "cpp" / "shmem-payloads"
JAVA_DIR = SUITE_ROOT / "java" / "shmem-payloads"
JAVA_CP = JAVA_DIR / "build" / "classes"
PYTHON_DIR = SUITE_ROOT / "python" / "shmem-payloads"
RUST_DIR = SUITE_ROOT / "rust" / "shmem-payloads"

LANGS = ("zig", "c", "cpp", "java", "python", "rust")

# (subscriber, publisher): self-test per language, plus a cross-binding cycle
# covering every language as both -- raw_loan_cross_binding_smoke_test.py's
# PAIRS.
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

# (subscriber, publisher), best-effort.
BEST_EFFORT_PAIRS = [
    ("zig", "c"),
    ("c", "cpp"),
    ("cpp", "java"),
    ("java", "python"),
    ("python", "rust"),
    ("rust", "zig"),
]

# (publisher, killed reader, late reader).
READER_KILLED = [
    ("zig", "c", "java"),
    ("c", "zig", "python"),
    ("cpp", "java", "zig"),
    ("java", "python", "rust"),
    ("python", "rust", "cpp"),
    ("rust", "cpp", "c"),
]

# (publisher, killed; reader outliving it).
WRITER_KILLED = [
    ("zig", "c"),
    ("c", "zig"),
    ("cpp", "java"),
    ("java", "python"),
    ("python", "rust"),
    ("rust", "cpp"),
]

# Shared memory with payloads by reference (the default once enabled), a
# lease short enough that a killed participant's matches end in seconds, and
# a frequent sweep for its leftovers.
ZZDDS_TOML = """\
[default_participant_config.participant]
lease_duration_ms = 2000
announcement_period_ms = 500

[default_participant_config.transport.shmem]
enabled = true
payloads = true
sweep_interval_ms = 500
"""


def build_all(zig_out: Path) -> bool:
    print("== Building zig/shmem-payloads ==")
    zig_out_dir = ZIG_DIR / "zig-out"
    zig_out_dir.mkdir(parents=True, exist_ok=True)
    if not run_build(zig_build_cmd(), cwd=ZIG_DIR, log_path=zig_out_dir / "build.log"):
        print(f"FAIL: zig/shmem-payloads build -- see {zig_out_dir}/build.log", file=sys.stderr)
        return False

    for dir_, name in ((C_DIR, "c/shmem-payloads"), (CPP_DIR, "cpp/shmem-payloads")):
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

    print("== Building java/shmem-payloads ==")
    build_log_dir = JAVA_DIR / "build"
    build_log_dir.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["ZZDDS_ZIG_OUT"] = str(zig_out)
    if not run_build([sys.executable, str(JAVA_DIR / "build.py")], cwd=JAVA_DIR, log_path=build_log_dir / "build.log", env=env):
        print(f"FAIL: java/shmem-payloads build -- see {build_log_dir}/build.log", file=sys.stderr)
        return False

    print("== Building python/shmem-payloads ==")
    py_log_dir = PYTHON_DIR / "build"
    py_log_dir.mkdir(parents=True, exist_ok=True)
    if not run_build([sys.executable, str(PYTHON_DIR / "build.py")], cwd=PYTHON_DIR, log_path=py_log_dir / "build.log", env=env):
        print(f"FAIL: python/shmem-payloads build -- see {py_log_dir}/build.log", file=sys.stderr)
        return False

    print("== Building rust/shmem-payloads ==")
    rs_log_dir = RUST_DIR / "build"
    rs_log_dir.mkdir(parents=True, exist_ok=True)
    if not run_build([sys.executable, str(RUST_DIR / "build.py")], cwd=RUST_DIR, log_path=rs_log_dir / "build.log", env=env):
        print(f"FAIL: rust/shmem-payloads build -- see {rs_log_dir}/build.log", file=sys.stderr)
        return False

    for bin_ in (
        executable_path(ZIG_DIR / "zig-out" / "bin" / "shmem_payloads_publisher"),
        executable_path(ZIG_DIR / "zig-out" / "bin" / "shmem_payloads_subscriber"),
        executable_path(C_DIR / "build" / "shmem_payloads_publisher"),
        executable_path(C_DIR / "build" / "shmem_payloads_subscriber"),
        executable_path(CPP_DIR / "build" / "shmem_payloads_publisher"),
        executable_path(CPP_DIR / "build" / "shmem_payloads_subscriber"),
        executable_path(RUST_DIR / "build" / "shmem_payloads_publisher"),
        executable_path(RUST_DIR / "build" / "shmem_payloads_subscriber"),
    ):
        if not bin_.is_file():
            print(f"FAIL: expected binary not found: {bin_}", file=sys.stderr)
            return False
    if not JAVA_CP.is_dir():
        print(f"FAIL: expected Java classes dir not found: {JAVA_CP}", file=sys.stderr)
        return False
    return True


def publisher_cmd(lang: str, zig_out: Path) -> list[str]:
    return {
        "zig": [str(executable_path(ZIG_DIR / "zig-out" / "bin" / "shmem_payloads_publisher"))],
        "c": [str(executable_path(C_DIR / "build" / "shmem_payloads_publisher"))],
        "cpp": [str(executable_path(CPP_DIR / "build" / "shmem_payloads_publisher"))],
        "java": java_cmd(zig_out, JAVA_CP, "Publisher"),
        "python": python_cmd(PYTHON_DIR / "publisher.py"),
        "rust": [str(executable_path(RUST_DIR / "build" / "shmem_payloads_publisher"))],
    }[lang]


def subscriber_cmd(lang: str, zig_out: Path) -> list[str]:
    return {
        "zig": [str(executable_path(ZIG_DIR / "zig-out" / "bin" / "shmem_payloads_subscriber"))],
        "c": [str(executable_path(C_DIR / "build" / "shmem_payloads_subscriber"))],
        "cpp": [str(executable_path(CPP_DIR / "build" / "shmem_payloads_subscriber"))],
        "java": java_cmd(zig_out, JAVA_CP, "Subscriber"),
        "python": python_cmd(PYTHON_DIR / "subscriber.py"),
        "rust": [str(executable_path(RUST_DIR / "build" / "shmem_payloads_subscriber"))],
    }[lang]


class Run:
    """One case's processes, in a directory of their own holding the
    zzdds.toml that enables shared memory."""

    def __init__(self, name: str, zig_out: Path) -> None:
        self.dir = SUITE_ROOT / "interop" / ".smoke-logs" / f"shmem-payloads-{name}"
        if self.dir.exists():
            shutil.rmtree(self.dir)
        self.dir.mkdir(parents=True)
        (self.dir / "zzdds.toml").write_text(ZZDDS_TOML)
        self.zig_out = zig_out
        self.env = run_env(zig_out)

    def start(self, cmd: list[str], log: str, *args: str) -> LiveProcess:
        return LiveProcess(cmd + ["-d", DOMAIN, *args], cwd=self.dir, env=self.env, log_path=self.dir / log)


def no_failures(*procs: LiveProcess) -> bool:
    # Belt-and-suspenders: the apps exit nonzero on a "FAIL:" line already.
    return all("FAIL:" not in p.log_text() for p in procs)


def took_all(sub: LiveProcess, count: int) -> bool:
    text = sub.log_text()
    return all(f"Subscriber: received seq={seq} intact." in text for seq in range(count))


def run_pair(subscriber_lang: str, publisher_lang: str, zig_out: Path, best_effort: bool) -> bool:
    kind = "best-effort" if best_effort else "reliable"
    label = f"{kind}: {subscriber_lang} subscriber <- {publisher_lang} publisher"
    run = Run(f"{kind}-{subscriber_lang}-{publisher_lang}", zig_out)
    flags = ["-b"] if best_effort else []
    sub = run.start(subscriber_cmd(subscriber_lang, zig_out), "sub.log", "-n", str(FRAMES), *flags)
    pub = run.start(publisher_cmd(publisher_lang, zig_out), "pub.log", "-n", str(FRAMES), *flags)

    pub.wait(PROC_TIMEOUT_S)
    pub_rc = pub.stop()
    sub.wait(PROC_TIMEOUT_S)
    sub_rc = sub.stop()

    ok = pub_rc == 0 and sub_rc == 0
    ok = ok and "Publisher: done." in pub.log_text()
    ok = ok and "Subscriber: done." in sub.log_text()
    ok = ok and took_all(sub, FRAMES)
    if publisher_lang == "zig":
        ok = ok and "Publisher: lent " in pub.log_text()
    if subscriber_lang == "zig":
        ok = ok and "Subscriber: resolved " in sub.log_text()
    ok = ok and no_failures(pub, sub)
    if ok:
        print(f"OK: {label}")
        return True
    print_fail(label, f"pub_rc={pub_rc} sub_rc={sub_rc}", ("publisher", pub), ("subscriber", sub))
    return False


def run_reader_killed(publisher_lang: str, killed_lang: str, late_lang: str, zig_out: Path) -> bool:
    label = f"reader killed: {publisher_lang} publisher, {killed_lang} reader killed holding frames, {late_lang} reader joining late"
    run = Run(f"reader-killed-{publisher_lang}-{killed_lang}-{late_lang}", zig_out)
    n = ["-n", str(KILL_FRAMES)]
    killed = run.start(subscriber_cmd(killed_lang, zig_out), "killed.log", *n, "--hold", "5")
    pub = run.start(publisher_cmd(publisher_lang, zig_out), "pub.log", *n, "--period-ms", "100", "--expect-reset")

    held = killed.wait_for_output("Subscriber: holding", PROC_TIMEOUT_S)
    killed.proc.kill()
    killed.stop()
    late = run.start(subscriber_cmd(late_lang, zig_out), "late.log", *n, "--late")

    late.wait(PROC_TIMEOUT_S)
    late_rc = late.stop()
    pub.wait(PROC_TIMEOUT_S)
    pub_rc = pub.stop()

    ok = held and pub_rc == 0 and late_rc == 0
    ok = ok and "Publisher: done." in pub.log_text()
    ok = ok and "Subscriber: done." in late.log_text()
    ok = ok and f"Subscriber: received seq={KILL_FRAMES - 1} intact." in late.log_text()
    if publisher_lang == "zig":
        ok = ok and "Publisher: reset the accounting of " in pub.log_text()
    ok = ok and no_failures(pub, killed, late)
    if ok:
        print(f"OK: {label}")
        return True
    print_fail(label, f"held={held} pub_rc={pub_rc} late_rc={late_rc}", ("publisher", pub), ("killed reader", killed), ("late reader", late))
    return False


def run_writer_killed(publisher_lang: str, subscriber_lang: str, zig_out: Path) -> bool:
    label = f"writer killed: {publisher_lang} publisher killed while a {subscriber_lang} reader holds its frames"
    run = Run(f"writer-killed-{publisher_lang}-{subscriber_lang}", zig_out)
    n = ["-n", str(FRAMES)]
    sub = run.start(subscriber_cmd(subscriber_lang, zig_out), "sub.log", *n, "--outlive")
    pub = run.start(publisher_cmd(publisher_lang, zig_out), "pub.log", *n, "--hang")

    held = sub.wait_for_output("Subscriber: holding", PROC_TIMEOUT_S)
    # The publisher prints its marker a period after its last write: the
    # reader can hold every frame before then.
    wrote = pub.wait_for_output("Publisher: wrote all; waiting to be killed.", PROC_TIMEOUT_S)
    pub.proc.kill()
    pub.stop()
    sub.wait(PROC_TIMEOUT_S)
    sub_rc = sub.stop()

    ok = held and wrote and sub_rc == 0
    ok = ok and "Subscriber: the writer is gone." in sub.log_text()
    ok = ok and f"Subscriber: took {FRAMES} frames intact after the writer died." in sub.log_text()
    ok = ok and "Subscriber: done." in sub.log_text()
    ok = ok and no_failures(pub, sub)
    if ok:
        print(f"OK: {label}")
        return True
    print_fail(label, f"held={held} wrote={wrote} sub_rc={sub_rc}", ("publisher", pub), ("subscriber", sub))
    return False


def main() -> int:
    for tool in ("zig", "cmake", "java", "rustc"):
        if not require_tool(tool):
            return 1
    zig_out = zzdds_zig_out()

    if not build_all(zig_out):
        return 1

    results = []
    for subscriber_lang, publisher_lang in PAIRS:
        results.append(run_pair(subscriber_lang, publisher_lang, zig_out, best_effort=False))
    for subscriber_lang, publisher_lang in BEST_EFFORT_PAIRS:
        results.append(run_pair(subscriber_lang, publisher_lang, zig_out, best_effort=True))
    for publisher_lang, killed_lang, late_lang in READER_KILLED:
        results.append(run_reader_killed(publisher_lang, killed_lang, late_lang, zig_out))
    for publisher_lang, subscriber_lang in WRITER_KILLED:
        results.append(run_writer_killed(publisher_lang, subscriber_lang, zig_out))

    if not all(results):
        print(f"FAIL: shmem-payloads cross-binding integration test ({results.count(False)} of {len(results)} runs failed)", file=sys.stderr)
        return 1
    print(f"OK: all {len(results)} shmem-payloads runs ({', '.join(LANGS)}) passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
