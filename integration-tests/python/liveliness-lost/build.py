#!/usr/bin/env python3
from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "examples"))
from _common import python_build_idl, zzdds_zig_out

SCRIPT_DIR = Path(__file__).resolve().parent


def main() -> int:
    return python_build_idl(zzdds_zig_out(), SCRIPT_DIR / "idl" / "liveliness_event.idl", SCRIPT_DIR / "build" / "gen")


if __name__ == "__main__":
    sys.exit(main())
