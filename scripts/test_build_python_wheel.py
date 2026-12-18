#!/usr/bin/env python3
"""Unit tests for scripts/build_python_wheel.py."""
from __future__ import annotations

import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

import build_python_wheel as bpw


class NormalizeVersionTests(unittest.TestCase):
    def test_release_and_dev_versions(self) -> None:
        self.assertEqual(bpw.normalize_pep440_version("0.3.15-zig.0.17.1-dev"), "0.3.15.dev0")
        self.assertEqual(bpw.normalize_pep440_version("0.3.16-zig.0.17.1"), "0.3.16")
        self.assertEqual(bpw.normalize_pep440_version("v0.4.0"), "0.4.0")
        self.assertEqual(bpw.normalize_pep440_version("1.0.0-rc.2"), "1.0.0rc2")
        self.assertEqual(bpw.normalize_pep440_version("0.3.16"), "0.3.16")

    def test_rejects_invalid_version(self) -> None:
        with self.assertRaises(ValueError):
            bpw.normalize_pep440_version("not-a-version")


class PlatformTagTests(unittest.TestCase):
    def test_windows_tags(self) -> None:
        self.assertEqual(bpw.detect_platform_tag([], sys_platform="win32", machine="AMD64"), "win_amd64")
        self.assertEqual(bpw.detect_platform_tag([], sys_platform="win32", machine="ARM64"), "win_arm64")

    def test_linux_manylinux_detection(self) -> None:
        dyn_out = (
            " 0x0000000000000001 (NEEDED) Shared library: [libzzdds.so]\n"
            " 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n"
            " 0x0000000000000001 (NEEDED) Shared library: [ld-linux-x86-64.so.2]\n"
        )
        ver_out = "GLIBC_2.17 GLIBC_2.34 GLIBC_2.36"

        def fake_run(cmd: list[str], **_kwargs: object) -> mock.MagicMock:
            proc = mock.MagicMock()
            proc.returncode = 0
            proc.stdout = dyn_out if "-d" in cmd else ver_out
            return proc

        with mock.patch("shutil.which", return_value="/usr/bin/readelf"), mock.patch("subprocess.run", side_effect=fake_run):
            tag = bpw.detect_platform_tag([Path("libzzdds.so")], sys_platform="linux", machine="x86_64")
        self.assertEqual(tag, "manylinux_2_36_x86_64")

    def test_linux_falls_back_on_unknown_needed_lib(self) -> None:
        dyn_out = (
            " 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n"
            " 0x0000000000000001 (NEEDED) Shared library: [libcustom_foo.so.1]\n"
        )
        proc = mock.MagicMock(returncode=0, stdout=dyn_out)
        with mock.patch("shutil.which", return_value="/usr/bin/readelf"), mock.patch("subprocess.run", return_value=proc):
            tag = bpw.detect_platform_tag([Path("libzzdds.so")], sys_platform="linux", machine="aarch64")
        self.assertEqual(tag, "linux_aarch64")

    def test_macos_minos_detection(self) -> None:
        otool_out = "cmd LC_BUILD_VERSION\n    platform 1\n    minos 26.7\n    sdk 26.7\n"
        proc = mock.MagicMock(returncode=0, stdout=otool_out)
        with mock.patch("shutil.which", return_value="/usr/bin/otool"), mock.patch("subprocess.run", return_value=proc):
            tag = bpw.detect_platform_tag([Path("libzzdds.dylib")], sys_platform="darwin", machine="arm64")
        self.assertEqual(tag, "macosx_26_0_arm64")

    def test_macos_10_x_keeps_minor_version(self) -> None:
        otool_out = "cmd LC_BUILD_VERSION\n    platform 1\n    minos 10.15\n    sdk 10.15\n"
        proc = mock.MagicMock(returncode=0, stdout=otool_out)
        with mock.patch("shutil.which", return_value="/usr/bin/otool"), mock.patch("subprocess.run", return_value=proc):
            tag = bpw.detect_platform_tag([Path("libzzdds.dylib")], sys_platform="darwin", machine="x86_64")
        self.assertEqual(tag, "macosx_10_15_x86_64")


class BuildWheelTests(unittest.TestCase):
    def _make_fake_prefix(self, root: Path, *, windows: bool = False) -> Path:
        py_zzdds = root / "python" / "zzdds"
        py_cdr = root / "python" / "zidl_cdr"
        py_zzdds.mkdir(parents=True)
        py_cdr.mkdir(parents=True)
        for name in ("__init__.py", "dcps.py", "zzdds.py", "runtime.py", "py.typed", "_zzdds_py.pyi", "_zidl_cli.py"):
            (py_zzdds / name).write_text(f"# {name}\n", encoding="utf-8")
        (py_zzdds / "__pycache__").mkdir()
        (py_zzdds / "__pycache__" / "dcps.cpython-312.pyc").write_bytes(b"stale")
        (py_cdr / "__init__.py").write_text("# zidl_cdr\n", encoding="utf-8")
        (py_cdr / "py.typed").write_text("", encoding="utf-8")

        (root / "bin").mkdir()
        if windows:
            (py_zzdds / "_zzdds_py.pyd").write_bytes(b"MZ_EXT")
            (root / "bin" / "zzdds.dll").write_bytes(b"MZ_DLL")
            (root / "bin" / "zidl.exe").write_bytes(b"MZ_ZIDL")
        else:
            (py_zzdds / "_zzdds_py.abi3.so").write_bytes(b"\x7fELF_EXT")
            (root / "lib").mkdir()
            (root / "lib" / "libzzdds.so").write_bytes(b"\x7fELF_LIB")
            (root / "bin" / "zidl").write_bytes(b"\x7fELF_ZIDL")
        plugin = "zidl-gen-zzdds.exe" if windows else "zidl-gen-zzdds"
        (root / "bin" / plugin).write_bytes(b"ZZDDS_PLUGIN")
        return root

    def test_build_linux_wheel_layout_and_record(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            prefix = self._make_fake_prefix(td_path / "prefix", windows=False)
            out_dir = td_path / "dist"
            whl = bpw.build_wheel(
                prefix,
                out_dir,
                version="0.3.16-zig.0.17.1",
                platform_tag="manylinux_2_36_x86_64",
            )
            self.assertEqual(whl.name, "zzdds-0.3.16-cp311-abi3-manylinux_2_36_x86_64.whl")
            with zipfile.ZipFile(whl) as zf:
                names = set(zf.namelist())
                self.assertIn("zzdds/__init__.py", names)
                self.assertIn("zzdds/py.typed", names)
                self.assertIn("zzdds/_zzdds_py.pyi", names)
                self.assertIn("zzdds/_zzdds_py.abi3.so", names)
                self.assertIn("zzdds/libzzdds.so", names)
                self.assertIn("zzdds/bin/zidl", names)
                self.assertIn("zidl_cdr/__init__.py", names)
                self.assertIn("zidl_cdr/py.typed", names)
                self.assertIn("zzdds-0.3.16.dist-info/METADATA", names)
                self.assertIn("zzdds-0.3.16.dist-info/WHEEL", names)
                self.assertIn("zzdds-0.3.16.dist-info/entry_points.txt", names)
                self.assertIn("zzdds-0.3.16.dist-info/RECORD", names)
                self.assertFalse(any("__pycache__" in n or n.endswith(".pyc") for n in names))
                for tool in ("zidl", "zidl-gen-zzdds"):
                    info = zf.getinfo(f"zzdds/bin/{tool}")
                    self.assertEqual((info.external_attr >> 16) & 0o777, 0o755)
                record = zf.read("zzdds-0.3.16.dist-info/RECORD").decode("utf-8")
                self.assertIn("zzdds/libzzdds.so,sha256=", record)
                self.assertIn("zzdds/bin/zidl-gen-zzdds,sha256=", record)
                self.assertTrue(record.endswith("zzdds-0.3.16.dist-info/RECORD,,\n"))

    def test_build_windows_wheel_bundles_dll_and_exe(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            prefix = self._make_fake_prefix(td_path / "prefix", windows=True)
            whl = bpw.build_wheel(
                prefix,
                td_path / "dist",
                version="0.3.16-zig.0.17.1-dev",
                platform_tag="win_amd64",
            )
            self.assertEqual(whl.name, "zzdds-0.3.16.dev0-cp311-abi3-win_amd64.whl")
            with zipfile.ZipFile(whl) as zf:
                names = set(zf.namelist())
                self.assertIn("zzdds/_zzdds_py.pyd", names)
                self.assertIn("zzdds/zzdds.dll", names)
                self.assertIn("zzdds/bin/zidl.exe", names)
                self.assertIn("zzdds/bin/zidl-gen-zzdds.exe", names)

    def test_codegen_tools_are_optional_as_a_pair(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            prefix = self._make_fake_prefix(root / "prefix")
            (prefix / "bin/zidl-gen-zzdds").unlink()
            args = dict(version="0.3.16", platform_tag="linux_x86_64")
            with self.assertRaisesRegex(FileNotFoundError, "zidl-gen-zzdds"):
                bpw.build_wheel(prefix, root / "dist", **args)
            whl = bpw.build_wheel(prefix, root / "dist", include_zidl=False, **args)
            with zipfile.ZipFile(whl) as zf:
                self.assertFalse(any(n.startswith("zzdds/bin/") or n.endswith("/entry_points.txt")
                                     for n in zf.namelist()))

    def test_bundled_tools_raise_minimum_os_platform_tag(self) -> None:
        for tool in ("zidl", "zidl-gen-zzdds"):
            with self.subTest(tool=tool):
                self._check_minimum_os_platform_tag(tool)

    def _check_minimum_os_platform_tag(self, tool: str) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            prefix = self._make_fake_prefix(td_path / "prefix", windows=False)
            seen_binaries: list[str] = []

            def fake_run(cmd: list[str], **_kwargs: object) -> mock.MagicMock:
                target = Path(cmd[-1]).name
                seen_binaries.append(target)
                proc = mock.MagicMock(returncode=0)
                if "-d" in cmd:
                    proc.stdout = " 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n"
                else:
                    proc.stdout = "GLIBC_2.39" if target == tool else "GLIBC_2.34"
                return proc

            with (
                mock.patch.object(bpw.sys, "platform", "linux"),
                mock.patch("platform.machine", return_value="x86_64"),
                mock.patch("shutil.which", return_value="/usr/bin/readelf"),
                mock.patch("subprocess.run", side_effect=fake_run),
            ):
                whl = bpw.build_wheel(prefix, td_path / "dist", version="0.3.16-zig.0.17.1")

            self.assertIn("zidl", seen_binaries)
            self.assertIn("zidl-gen-zzdds", seen_binaries)
            self.assertEqual(whl.name, "zzdds-0.3.16-cp311-abi3-manylinux_2_39_x86_64.whl")


if __name__ == "__main__":
    unittest.main()
