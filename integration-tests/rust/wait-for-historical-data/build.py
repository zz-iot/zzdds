#!/usr/bin/env python3
from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "examples"))
from _common import rust_build_example, zzdds_zig_out

SCRIPT_DIR = Path(__file__).resolve().parent


def main() -> int:
    return rust_build_example(
        zzdds_zig_out(),
        SCRIPT_DIR,
        [SCRIPT_DIR / "idl" / "history_event.idl"],
        [
            ("wait_for_historical_data_publisher", SCRIPT_DIR / "src" / "publisher.rs"),
            ("wait_for_historical_data_subscriber", SCRIPT_DIR / "src" / "subscriber.rs"),
        ],
    )


if __name__ == "__main__":
    sys.exit(main())
