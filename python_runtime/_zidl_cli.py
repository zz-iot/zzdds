"""Entry-point wrapper invoking the bundled zidl IDL compiler."""
from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path


def find_zidl() -> Path:
    exe = "zidl.exe" if sys.platform == "win32" else "zidl"
    pkg_dir = Path(__file__).resolve().parent
    for cand in (
        pkg_dir / "bin" / exe,
        pkg_dir.parent.parent / "bin" / exe,
    ):
        if cand.is_file():
            return cand
    raise FileNotFoundError(f"bundled {exe} not found relative to {pkg_dir}")


def main(argv: list[str] | None = None) -> int:
    zidl = find_zidl()
    args = sys.argv[1:] if argv is None else argv
    if sys.platform != "win32" and argv is None:
        os.execv(str(zidl), [str(zidl), *args])
    return subprocess.run([str(zidl), *args]).returncode


if __name__ == "__main__":
    raise SystemExit(main())
