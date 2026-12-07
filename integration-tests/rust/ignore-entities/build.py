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
        [SCRIPT_DIR / "idl" / "ignore_event.idl"],
        [
            ("ignore_entities_ignorer", SCRIPT_DIR / "src" / "ignorer.rs"),
            ("ignore_entities_peer", SCRIPT_DIR / "src" / "peer.rs"),
            ("ignore_entities_bystander", SCRIPT_DIR / "src" / "bystander.rs"),
        ],
    )


if __name__ == "__main__":
    sys.exit(main())
