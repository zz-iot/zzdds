#!/usr/bin/env python3
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from _common import LiveProcess, python_cmd, require_path, run_env, zzdds_zig_out

SCRIPT_DIR = Path(__file__).resolve().parent
GEN_DIR = SCRIPT_DIR / "build" / "gen"
PROC_TIMEOUT_S = 40


def main() -> int:
    if not require_path(GEN_DIR / "catchup_sample.py", "Run build.py first."):
        return 1
    env = run_env(zzdds_zig_out())
    extra_args = sys.argv[1:]

    print("Starting publisher (writes historical batch immediately)...")
    pub = LiveProcess(python_cmd(SCRIPT_DIR / "publisher.py", *extra_args), env=env)
    time.sleep(2)

    print("Starting subscriber (late joiner)...")
    sub = LiveProcess(python_cmd(SCRIPT_DIR / "subscriber.py", *extra_args), env=env)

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
