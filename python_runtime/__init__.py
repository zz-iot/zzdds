"""zzdds Python language binding (Python 3.11+ abi3)."""
from __future__ import annotations

import os
import sys

_DLL_DIR_HANDLES: list[object] = []
if sys.platform == "win32" and hasattr(os, "add_dll_directory"):
    _here = os.path.dirname(os.path.abspath(__file__))
    _seen_dirs: set[str] = set()
    for _cand in (
        _here,
        os.path.normpath(os.path.join(_here, "..", "..", "bin")),
        os.path.normpath(os.path.join(_here, "..", "..", "lib")),
        *os.environ.get("PATH", "").split(os.pathsep),
    ):
        if not _cand:
            continue
        _norm = os.path.normcase(os.path.normpath(_cand))
        if _norm in _seen_dirs:
            continue
        _seen_dirs.add(_norm)
        if os.path.isdir(_cand) and os.path.isfile(os.path.join(_cand, "zzdds.dll")):
            try:
                _DLL_DIR_HANDLES.append(os.add_dll_directory(_cand))
            except OSError:
                pass

from .dcps import DDS  # noqa: E402
from .zzdds import zzdds as ext  # noqa: E402
from . import runtime  # noqa: E402

__all__ = ["DDS", "ext", "runtime"]
