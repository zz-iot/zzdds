#!/usr/bin/env python3
"""Generates Python IDL types/wrappers for every Python example under this directory.

Usage: ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./build_all.py
"""
from __future__ import annotations

import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent


def main() -> int:
    for example_dir in sorted(SCRIPT_DIR.iterdir()):
        build_script = example_dir / "build.py"
        if not build_script.is_file():
            continue
        print(f"== Building {example_dir.name} ==")
        rc = subprocess.run([sys.executable, "-B", str(build_script)]).returncode
        if rc != 0:
            return rc
    return 0


if __name__ == "__main__":
    sys.exit(main())
