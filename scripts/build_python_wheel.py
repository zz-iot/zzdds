#!/usr/bin/env python3
"""Build a self-contained Python 3.11+ abi3 wheel (.whl) from a zzdds install prefix.

Packages the prebuilt `zzdds` Python binding (`dcps.py`, `zzdds.py`, `runtime.py`,
`_zzdds_py.abi3.so`/`.pyd`, `_zzdds_py.pyi`, `py.typed`), the bundled `libzzdds`
shared library (resolved via `$ORIGIN` / `@loader_path` / `os.add_dll_directory`),
`zidl_cdr`, and (by default) the `zidl` console script with the IDL compiler
and its sibling `zidl-gen-zzdds` plugin.

Uses only the Python standard library so CI and release runners do not need
third-party wheel build dependencies.
"""
from __future__ import annotations

import argparse
import base64
import csv
import hashlib
import io
import platform
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
ZIP_TIMESTAMP = (2020, 1, 1, 0, 0, 0)

# Core glibc/ELF libraries allowed by PEP 600 manylinux (plus our own bundled libzzdds).
_MANYLINUX_ALLOWED_NEEDED = {
    "libc.so.6",
    "libm.so.6",
    "libpthread.so.0",
    "libdl.so.2",
    "librt.so.1",
    "libgcc_s.so.1",
    "libutil.so.1",
    "libresolv.so.2",
    "libzzdds.so",
}

_PEP440_RE = re.compile(r"^\d+(?:\.\d+)*(?:(?:a|b|rc)\d+)?(?:\.post\d+)?(?:\.dev\d+)?$")


def read_zon_version(zon_path: Path) -> str:
    text = zon_path.read_text(encoding="utf-8")
    m = re.search(r'\.version\s*=\s*"([^"]+)"', text)
    if not m:
        raise ValueError(f"could not find .version in {zon_path}")
    return m.group(1)


def normalize_pep440_version(raw: str) -> str:
    """Convert a zzdds semver/build.zig.zon version to a clean PEP 440 version.

    Strips any `-zig.<ver>` metadata suffix and avoids `+` local version labels
    so GitHub Release asset uploads never rewrite wheel filenames.
    """
    ver = raw.strip()
    if ver.startswith("v") and len(ver) > 1 and ver[1].isdigit():
        ver = ver[1:]
    is_dev = False
    if ver.endswith("-dev"):
        is_dev = True
        ver = ver[: -len("-dev")]
    elif ver.endswith(".dev0"):
        is_dev = True
        ver = ver[: -len(".dev0")]
    # Drop zzdds's `-zig.<x.y.z>` toolchain metadata suffix if present.
    ver = re.sub(r"-zig\.[0-9A-Za-z.]+$", "", ver)
    # Convert `-rc.1` / `-alpha.1` / `-beta.1` semver prereleases to PEP 440.
    ver = re.sub(r"-(?:alpha|a)\.?(\d+)$", r"a\1", ver)
    ver = re.sub(r"-(?:beta|b)\.?(\d+)$", r"b\1", ver)
    ver = re.sub(r"-rc\.?(\d+)$", r"rc\1", ver)
    if is_dev:
        ver = f"{ver}.dev0"
    if not _PEP440_RE.match(ver):
        raise ValueError(f"cannot normalize {raw!r} to a valid PEP 440 version (got {ver!r})")
    return ver


def _normalize_linux_arch(machine: str) -> str:
    m = machine.lower()
    if m in ("x86_64", "amd64"):
        return "x86_64"
    if m in ("aarch64", "arm64"):
        return "aarch64"
    return re.sub(r"[^0-9A-Za-z]+", "_", m)


def _detect_linux_platform_tag(binaries: list[Path], machine: str | None = None) -> str:
    arch = _normalize_linux_arch(machine or platform.machine())
    readelf = shutil.which("readelf")
    if not readelf:
        return f"linux_{arch}"

    max_glibc: tuple[int, int] | None = None
    saw_libc = False
    for binary in binaries:
        dyn = subprocess.run(
            [readelf, "-d", str(binary)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if dyn.returncode != 0:
            return f"linux_{arch}"
        for needed in re.findall(r"\(NEEDED\)\s+Shared library:\s+\[([^\]]+)\]", dyn.stdout):
            if needed.startswith("ld-musl-"):
                return f"linux_{arch}"
            if needed == "libc.so.6":
                saw_libc = True
            elif needed.startswith("ld-linux-"):
                continue
            elif needed not in _MANYLINUX_ALLOWED_NEEDED:
                return f"linux_{arch}"

        ver = subprocess.run(
            [readelf, "-V", str(binary)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if ver.returncode != 0:
            return f"linux_{arch}"
        for maj_s, min_s in re.findall(r"GLIBC_(\d+)\.(\d+)", ver.stdout):
            cand = (int(maj_s), int(min_s))
            if max_glibc is None or cand > max_glibc:
                max_glibc = cand

    if not saw_libc or max_glibc is None:
        return f"linux_{arch}"
    maj, minor = max(max_glibc, (2, 17))
    return f"manylinux_{maj}_{minor}_{arch}"


def _detect_macos_platform_tag(binaries: list[Path], machine: str | None = None) -> str:
    m = (machine or platform.machine()).lower()
    arch = "arm64" if m in ("arm64", "aarch64") else "x86_64"
    floor = (11, 0) if arch == "arm64" else (10, 15)
    otool = shutil.which("otool")
    if not otool:
        return f"macosx_{floor[0]}_{floor[1]}_{arch}"

    max_ver = floor
    for binary in binaries:
        proc = subprocess.run(
            [otool, "-l", str(binary)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if proc.returncode != 0:
            continue
        for maj_s, min_s in re.findall(r"\bminos\s+(\d+)\.(\d+)", proc.stdout):
            cand = (int(maj_s), int(min_s))
            if cand > max_ver:
                max_ver = cand
    # PEP 425 / packaging.tags only generates macosx_<major>_0_<arch> for macOS 11+
    # (non-zero minor versions like macosx_26_7_arm64 are rejected by pip).
    minor = 0 if max_ver[0] >= 11 else max_ver[1]
    return f"macosx_{max_ver[0]}_{minor}_{arch}"


def detect_platform_tag(binaries: list[Path], sys_platform: str | None = None, machine: str | None = None) -> str:
    plat = sys_platform or sys.platform
    if plat.startswith("linux"):
        return _detect_linux_platform_tag(binaries, machine)
    if plat == "darwin":
        return _detect_macos_platform_tag(binaries, machine)
    if plat == "win32":
        m = (machine or platform.machine()).lower()
        return "win_arm64" if m in ("arm64", "aarch64") else "win_amd64"
    raise ValueError(f"unsupported platform for wheel tag detection: {plat!r}")


def _find_extension_and_shlib(prefix: Path) -> tuple[Path, Path]:
    py_pkg = prefix / "python" / "zzdds"
    ext_candidates = [py_pkg / "_zzdds_py.abi3.so", py_pkg / "_zzdds_py.pyd"]
    ext = next((p for p in ext_candidates if p.is_file()), None)
    if ext is None:
        raise FileNotFoundError(f"no compiled _zzdds_py extension found under {py_pkg}")

    if ext.suffix == ".pyd":
        shlib_candidates = [prefix / "bin" / "zzdds.dll", prefix / "lib" / "zzdds.dll"]
    else:
        shlib_candidates = [prefix / "lib" / "libzzdds.so", prefix / "lib" / "libzzdds.dylib"]
    shlib = next((p for p in shlib_candidates if p.is_file()), None)
    if shlib is None:
        raise FileNotFoundError(
            f"no dynamic libzzdds library found under {prefix} (tried {[str(p) for p in shlib_candidates]})"
        )
    return ext, shlib


def _iter_package_files(root: Path, archive_prefix: str) -> list[tuple[str, Path, int]]:
    out: list[tuple[str, Path, int]] = []
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        if "__pycache__" in path.parts or path.suffix in (".pyc", ".pyo"):
            continue
        rel = path.relative_to(root).as_posix()
        mode = 0o755 if path.suffix in (".so", ".dylib", ".pyd", ".dll") else 0o644
        out.append((f"{archive_prefix}/{rel}", path, mode))
    return out


def _sha256_record_hash(data: bytes) -> str:
    digest = hashlib.sha256(data).digest()
    return "sha256=" + base64.urlsafe_b64encode(digest).rstrip(b"=").decode("ascii")


def build_wheel(
    prefix: Path,
    out_dir: Path,
    *,
    version: str,
    platform_tag: str | None = None,
    include_zidl: bool = True,
    license_path: Path | None = None,
    raw_version_note: str | None = None,
) -> Path:
    prefix = prefix.resolve()
    py_zzdds = prefix / "python" / "zzdds"
    py_zidl_cdr = prefix / "python" / "zidl_cdr"
    for req in (
        py_zzdds / "__init__.py",
        py_zzdds / "dcps.py",
        py_zzdds / "zzdds.py",
        py_zzdds / "runtime.py",
        py_zzdds / "py.typed",
        py_zzdds / "_zzdds_py.pyi",
        py_zzdds / "_zidl_cli.py",
        py_zidl_cdr / "__init__.py",
        py_zidl_cdr / "py.typed",
    ):
        if not req.is_file():
            raise FileNotFoundError(f"missing required Python SDK file in {prefix}: {req}")

    ext_path, shlib_path = _find_extension_and_shlib(prefix)
    tools: list[Path] = []
    if include_zidl:
        zidl_candidates = [prefix / "bin" / "zidl.exe", prefix / "bin" / "zidl"]
        zidl_bin = next((p for p in zidl_candidates if p.is_file()), None)
        if zidl_bin is None:
            raise FileNotFoundError(f"no bundled bin/zidl found under {prefix}")

        plugin = zidl_bin.with_name("zidl-gen-zzdds" + zidl_bin.suffix)
        if not plugin.is_file():
            raise FileNotFoundError(f"missing zzdds code generator plugin: {plugin}")
        tools = [zidl_bin, plugin]

    pep440_ver = normalize_pep440_version(version)
    tag_binaries = [shlib_path, ext_path, *tools]
    plat_tag = platform_tag or detect_platform_tag(tag_binaries)

    entries: list[tuple[str, bytes, int]] = []
    for arcname, src, mode in _iter_package_files(py_zzdds, "zzdds"):
        entries.append((arcname, src.read_bytes(), mode))
    # Bundle libzzdds alongside _zzdds_py so $ORIGIN / @loader_path / os.add_dll_directory(_here)
    # resolves it directly from site-packages/zzdds/ with no external env vars.
    entries.append((f"zzdds/{shlib_path.name}", shlib_path.read_bytes(), 0o755))

    for arcname, src, mode in _iter_package_files(py_zidl_cdr, "zidl_cdr"):
        entries.append((arcname, src.read_bytes(), mode))

    for tool in tools:
        entries.append((f"zzdds/bin/{tool.name}", tool.read_bytes(), 0o755))

    dist_info = f"zzdds-{pep440_ver}.dist-info"
    tag = f"cp311-abi3-{plat_tag}"

    desc_lines = [
        "Python 3.11+ abi3 binding for zzdds (native Zig DDS/RTPS implementation).",
        "",
        "Bundles the compiled _zzdds_py Stable ABI extension, libzzdds and zidl_cdr.",
    ]
    if include_zidl:
        desc_lines.append("Includes the zidl CLI and zidl-gen-zzdds plugin.")
    if raw_version_note and raw_version_note != pep440_ver:
        desc_lines.append("")
        desc_lines.append(f"Built from zzdds version {raw_version_note}.")

    metadata = "\n".join(
        [
            "Metadata-Version: 2.1",
            "Name: zzdds",
            f"Version: {pep440_ver}",
            "Summary: Python 3.11+ abi3 language binding for zzdds (DDS/RTPS)",
            "Home-page: https://github.com/zz-iot/zzdds",
            "License: Apache-2.0",
            "Requires-Python: >=3.11",
            "",
            *desc_lines,
            "",
        ]
    ).encode("utf-8")

    wheel_meta = "\n".join(
        [
            "Wheel-Version: 1.0",
            "Generator: zzdds-build-python-wheel",
            "Root-Is-Purelib: false",
            f"Tag: {tag}",
            "",
        ]
    ).encode("utf-8")

    top_level = "zzdds\nzidl_cdr\n".encode("utf-8")

    entries.append((f"{dist_info}/METADATA", metadata, 0o644))
    entries.append((f"{dist_info}/WHEEL", wheel_meta, 0o644))
    entries.append((f"{dist_info}/top_level.txt", top_level, 0o644))
    if include_zidl:
        entry_points = "[console_scripts]\nzidl = zzdds._zidl_cli:main\n".encode("utf-8")
        entries.append((f"{dist_info}/entry_points.txt", entry_points, 0o644))
    if license_path is not None and license_path.is_file():
        entries.append((f"{dist_info}/LICENSE", license_path.read_bytes(), 0o644))

    entries.sort(key=lambda item: item[0])

    # Guard against duplicate archive paths.
    seen: set[str] = set()
    for arcname, _, _ in entries:
        if arcname in seen:
            raise ValueError(f"duplicate archive member: {arcname}")
        seen.add(arcname)

    record_buf = io.StringIO()
    writer = csv.writer(record_buf, lineterminator="\n")
    for arcname, data, _ in entries:
        writer.writerow([arcname, _sha256_record_hash(data), str(len(data))])
    record_path = f"{dist_info}/RECORD"
    writer.writerow([record_path, "", ""])
    entries.append((record_path, record_buf.getvalue().encode("utf-8"), 0o644))

    out_dir.mkdir(parents=True, exist_ok=True)
    wheel_path = out_dir / f"zzdds-{pep440_ver}-{tag}.whl"
    with zipfile.ZipFile(wheel_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for arcname, data, mode in entries:
            zi = zipfile.ZipInfo(filename=arcname, date_time=ZIP_TIMESTAMP)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.create_system = 3  # Unix permissions respected by pip/wheel extractors
            zi.external_attr = (0o100000 | mode) << 16
            zf.writestr(zi, data)
    return wheel_path


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--prefix",
        type=Path,
        default=REPO_ROOT / "zig-out",
        help="zzdds install prefix built with -Dpython-binding=true (default: zig-out)",
    )
    ap.add_argument("--out-dir", type=Path, default=Path("."), help="output directory for the .whl")
    ap.add_argument(
        "--version",
        default=None,
        help="package version (default: read from build.zig.zon and normalize to PEP 440)",
    )
    ap.add_argument(
        "--platform-tag",
        default=None,
        help="override PEP 425 platform tag (default: auto-detect from host OS/arch and binary metadata)",
    )
    ap.add_argument(
        "--no-zidl",
        action="store_true",
        help="omit zidl, zidl-gen-zzdds and the console script",
    )
    args = ap.parse_args(argv)

    raw_ver = args.version or read_zon_version(REPO_ROOT / "build.zig.zon")
    lic = REPO_ROOT / "LICENSE"
    wheel_path = build_wheel(
        args.prefix,
        args.out_dir,
        version=raw_ver,
        platform_tag=args.platform_tag,
        include_zidl=not args.no_zidl,
        license_path=lic if lic.is_file() else None,
        raw_version_note=raw_ver,
    )
    print(wheel_path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
