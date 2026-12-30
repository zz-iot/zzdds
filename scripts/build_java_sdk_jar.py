#!/usr/bin/env python3
"""Compile the generated zzdds Java SDK sources into a deterministic jar."""
from __future__ import annotations

import argparse
import re
import subprocess
import tempfile
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]


def read_zon_version(zon_path: Path) -> str:
    text = zon_path.read_text(encoding="utf-8")
    m = re.search(r'\.version\s*=\s*"([^"]+)"', text)
    if not m:
        raise ValueError(f"could not find .version in {zon_path}")
    return m.group(1)


def manifest_line(key: str, value: str) -> bytes:
    raw = f"{key}: {value}".encode("ascii")
    pieces = [raw[:70]]
    raw = raw[70:]
    while raw:
        pieces.append(b" " + raw[:69])
        raw = raw[69:]
    return b"\r\n".join(pieces) + b"\r\n"


def build_jar(
    *,
    javac: str,
    dcps_dir: Path,
    ext_dir: Path,
    runtime_src: Path,
    zidl_cdr_jar: Path | None,
    output: Path,
    version: str,
    license_path: Path | None = None,
    extra_dirs: list[Path] | None = None,
) -> Path:
    sources = sorted(dcps_dir.glob("*.java")) + sorted(ext_dir.glob("*.java")) + [runtime_src]
    for extra in extra_dirs or []:
        sources += sorted(extra.glob("*.java"))
    if not sources:
        raise ValueError("no Java SDK source files found")

    with tempfile.TemporaryDirectory(prefix="zzdds-java-jar-") as temp:
        classes = Path(temp) / "classes"
        classes.mkdir(parents=True, exist_ok=True)
        cmd = [javac, "--release", "8", "-encoding", "UTF-8", "-d", str(classes)]
        if zidl_cdr_jar is not None:
            cmd.extend(["-cp", str(zidl_cdr_jar)])
        cmd.extend(str(p) for p in sources)
        subprocess.run(cmd, check=True)

        manifest_items = [
            ("Manifest-Version", "1.0"),
            ("Implementation-Title", "zzdds"),
            ("Implementation-Version", version),
        ]
        if zidl_cdr_jar is not None:
            manifest_items.append(("Class-Path", "zidl-cdr-java.jar"))
        manifest = b"".join(manifest_line(k, v) for k, v in manifest_items) + b"\r\n"

        entries: dict[str, bytes] = {"META-INF/MANIFEST.MF": manifest}
        if license_path is not None and license_path.is_file():
            entries["META-INF/LICENSE"] = license_path.read_bytes()
        for cls in sorted(classes.rglob("*.class")):
            entries[cls.relative_to(classes).as_posix()] = cls.read_bytes()

        output.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
            for name, data in entries.items():
                zi = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
                zi.create_system = 3
                zi.external_attr = 0o100644 << 16
                zi.compress_type = zipfile.ZIP_DEFLATED
                zf.writestr(zi, data, compresslevel=9)
    return output


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--javac", default="javac")
    ap.add_argument("--dcps-dir", required=True, type=Path)
    ap.add_argument("--ext-dir", required=True, type=Path)
    ap.add_argument("--runtime-src", required=True, type=Path)
    ap.add_argument("--zidl-cdr-jar", type=Path, default=None)
    ap.add_argument("--extra-dir", type=Path, action="append", default=[], help="more generated sources, e.g. the built-in types")
    ap.add_argument("--version", default=None)
    ap.add_argument("--output", required=True, type=Path)
    args = ap.parse_args(argv)

    version = args.version or read_zon_version(REPO_ROOT / "build.zig.zon")
    lic = REPO_ROOT / "LICENSE"
    build_jar(
        javac=args.javac,
        dcps_dir=args.dcps_dir,
        ext_dir=args.ext_dir,
        runtime_src=args.runtime_src,
        zidl_cdr_jar=args.zidl_cdr_jar,
        output=args.output,
        version=version,
        license_path=lic if lic.is_file() else None,
        extra_dirs=args.extra_dir,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
