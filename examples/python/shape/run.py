#!/usr/bin/env python3
"""Runs the zzdds Python shape example."""
from __future__ import annotations

import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from _common import LiveProcess, python_cmd, require_path, run_env, zzdds_zig_out

SCRIPT_DIR = Path(__file__).resolve().parent
GEN_DIR = SCRIPT_DIR / "build" / "gen"
PROC_TIMEOUT_S = 20
RECEIVED_RE = re.compile(r"^Square +[A-Z]+ +\d{3} \d{3} \[\d+\]", re.MULTILINE)


def wait_for_sample(sub: LiveProcess, timeout: float) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if RECEIVED_RE.search(sub.log_text()):
            return True
        if sub.poll() is not None:
            break
        time.sleep(0.1)
    return RECEIVED_RE.search(sub.log_text()) is not None


def main() -> int:
    if not require_path(GEN_DIR / "shape.py", "Run build.py first."):
        return 1
    env = run_env(zzdds_zig_out())

    print("Starting subscriber...")
    sub = LiveProcess(
        python_cmd(SCRIPT_DIR / "shape_main.py", "-S", "-i", "-1", "--read-period", "200"),
        env=env,
        log_path=SCRIPT_DIR / "build" / "sub.log",
    )
    time.sleep(1)

    print("Starting publisher...")
    pub = LiveProcess(
        python_cmd(SCRIPT_DIR / "shape_main.py", "-P", "-i", "10", "-w", "--write-period", "200"),
        env=env,
    )

    received = wait_for_sample(sub, PROC_TIMEOUT_S)
    pub.wait(PROC_TIMEOUT_S)
    pub_rc = pub.stop()
    sub_rc = sub.poll()
    if not received and sub_rc is None:
        received = wait_for_sample(sub, 5)
    sub.stop()

    if pub_rc != 0 or sub_rc is not None or not received:
        print(f"FAIL: pub_rc={pub_rc} sub_rc={sub_rc} received={received}", file=sys.stderr)
        print(sub.log_text(), file=sys.stderr)
        return 1
    print("OK: shape publisher and subscriber exchanged samples successfully.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
