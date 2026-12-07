#!/usr/bin/env python3
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from _common import LiveProcess, executable_path, require_path, run_env, zzdds_zig_out

SCRIPT_DIR = Path(__file__).resolve().parent
BUILD_DIR = SCRIPT_DIR / "build"
PROC_TIMEOUT_S = 40


def main() -> int:
    pub_bin = executable_path(BUILD_DIR / "catchup_pub")
    sub_bin = executable_path(BUILD_DIR / "catchup_sub")
    if not require_path(pub_bin, "Run build.py first.") or not require_path(sub_bin, "Run build.py first."):
        return 1
    env = run_env(zzdds_zig_out())
    extra_args = sys.argv[1:]

    print("Starting publisher (writes historical batch immediately)...")
    pub = LiveProcess([str(pub_bin), *extra_args], env=env)
    time.sleep(2)

    print("Starting subscriber (late joiner)...")
    sub = LiveProcess([str(sub_bin), *extra_args], env=env)

    pub.wait(PROC_TIMEOUT_S)
    pub_rc = pub.stop()
    sub.wait(PROC_TIMEOUT_S)
    sub_rc = sub.stop()

    if pub_rc != 0 or sub_rc != 0:
        print(f"FAIL: publisher rc={pub_rc} subscriber rc={sub_rc}", file=sys.stderr)
        return 1
    print("OK: publisher and subscriber both exited successfully.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
