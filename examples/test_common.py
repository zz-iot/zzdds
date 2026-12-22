"""Shared harness helpers (python -m unittest discover -s examples -p test_common.py)."""
import contextlib
import io
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import _common
from _common import LiveProcess, executable_path
from scripts import run_tsan_pubsub_pair as tsan


class ExecutablePathTests(unittest.TestCase):
    def test_platform_and_generator_layouts(self):
        for platform in ("win32", "linux", "darwin"):
            for directory in ("", "Debug"):
                with self.subTest(platform=platform, directory=directory):
                    with tempfile.TemporaryDirectory() as tmp, patch("_common.sys.platform", platform):
                        root = Path(tmp)
                        name = "sample.exe" if platform == "win32" else "sample"
                        binary = root / directory / name
                        binary.parent.mkdir(exist_ok=True)
                        binary.touch()
                        self.assertEqual(executable_path(root / "sample"), binary)

    def test_missing_debug_does_not_select_another_configuration(self):
        with tempfile.TemporaryDirectory() as tmp, patch("_common.sys.platform", "win32"):
            root = Path(tmp)
            (root / "Release").mkdir()
            (root / "Release" / "sample.exe").touch()
            self.assertEqual(executable_path(root / "sample"), root / "sample.exe")


class JavaClasspathTests(unittest.TestCase):
    def setUp(self):
        self.env = patch.dict(os.environ, {}, clear=True)
        self.env.start()
        self.addCleanup(self.env.stop)

    def test_inline_sdk_and_shared_runtime_sdk(self):
        with tempfile.TemporaryDirectory(prefix="java sdk ") as tmp:
            root = Path(tmp)
            classes = root / "classes"
            self.assertEqual(_common.java_classpath(root, classes), str(classes.resolve()))
            jar = root / "share/java/zidl-cdr-java.jar"
            jar.parent.mkdir(parents=True)
            jar.touch()
            for separator in (":", ";"):
                with patch("_common.os.pathsep", separator):
                    expected = separator.join(map(str, (classes.resolve(), jar.resolve())))
                    self.assertEqual(_common.java_classpath(root, classes), expected)
                    cmd = _common.java_cmd(root, classes, "Main")
                    self.assertEqual(cmd[cmd.index("-cp") + 1], expected)
            self.assertIn(str(jar.resolve()), _common.javac_cmd(root, "Main.java")[4])

    def test_sdk_sources_include_both_binding_packages(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            expected = []
            for name in ("dcps/Dcps.java", "ext/PublisherImpl.java", "runtime/ZzddsRuntime.java"):
                source = root / "java/io/zzdds" / name
                source.parent.mkdir(parents=True, exist_ok=True)
                source.touch()
                expected.append(str(source))
            self.assertEqual(_common.java_sdk_sources(root), sorted(expected))

    def test_ambiguous_jars_need_an_override(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            directory = root / "share/java"
            directory.mkdir(parents=True)
            jars = [directory / ("zidl-cdr-java-" + version + ".jar") for version in ("1", "2")]
            for jar in jars:
                jar.touch()
            with self.assertRaisesRegex(RuntimeError, "Multiple"):
                _common.java_classpath(root)
            with patch.dict(os.environ, {"ZIDL_CDR_JAR": str(jars[1])}):
                self.assertEqual(_common.java_classpath(root), str(jars[1].resolve()))

    def test_missing_explicit_jar_is_an_error(self):
        with patch.dict(os.environ, {"ZIDL_CDR_JAR": "/not-present/zidl-cdr-java.jar"}):
            with self.assertRaises(FileNotFoundError):
                _common.java_classpath(Path("sdk"))


SLEEPER = [sys.executable, "-c", "import time; time.sleep(60)"]


class StuckStackTests(unittest.TestCase):
    """stop() dumps stacks only for a process the caller expected to have exited."""

    def run_case(self, *, enabled: bool, waited: bool) -> int:
        env = {_common.STUCK_STACKS_ENV: "1"} if enabled else {}
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, env, clear=False), \
                patch("_common.dump_stacks") as dump:
            if not enabled:
                os.environ.pop(_common.STUCK_STACKS_ENV, None)
            proc = LiveProcess(SLEEPER, log_path=Path(tmp) / "p.log")
            if waited:
                self.assertIsNone(proc.wait(0.1))
            proc.stop(grace=5)
            return dump.call_count

    def test_dumps_when_enabled_and_wait_timed_out(self):
        self.assertEqual(self.run_case(enabled=True, waited=True), 1)

    def test_no_dump_for_deliberate_stop(self):
        self.assertEqual(self.run_case(enabled=True, waited=False), 0)

    def test_no_dump_when_disabled(self):
        self.assertEqual(self.run_case(enabled=False, waited=True), 0)

    def test_no_dump_for_process_that_exited(self):
        with tempfile.TemporaryDirectory() as tmp, \
                patch.dict(os.environ, {_common.STUCK_STACKS_ENV: "1"}), patch("_common.dump_stacks") as dump:
            proc = LiveProcess([sys.executable, "-c", "pass"], log_path=Path(tmp) / "p.log")
            proc.wait(30)
            proc.stop()
            self.assertEqual(dump.call_count, 0)


class TsanPairTests(unittest.TestCase):
    def run_pair(self, sub, pub, timeout, enabled=True):
        children = {}
        popen = subprocess.Popen
        dumps = []

        def start(cmd, **kwargs):
            proc = popen(cmd, **kwargs)
            children[proc.pid] = proc
            return proc

        def capture(pid, cmd):
            self.assertIsNone(children[pid].poll())
            self.assertEqual(cmd, children[pid].args)
            dumps.append(cmd)

        env = {_common.STUCK_STACKS_ENV: "1" if enabled else "0"}
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, env), \
                patch("subprocess.Popen", side_effect=start), patch("_common.dump_stacks", capture), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            rc = tsan.run_pair(sub, pub, Path(tmp) / "sub", Path(tmp) / "pub",
                               "received", "sent", 0, timeout, dict(os.environ))
        self.assertEqual(len(children), 2)
        for proc in children.values():
            self.assertIsNotNone(proc.returncode)
        return rc, dumps

    def test_both_timeouts_dump_live_processes_in_wait_order(self):
        sub, pub = SLEEPER + ["sub"], SLEEPER + ["pub"]
        self.assertEqual(self.run_pair(sub, pub, 0.1), (1, [pub, sub]))

    def test_disabled_timeouts_still_reap_both_children(self):
        self.assertEqual(self.run_pair(SLEEPER, SLEEPER, 0.1, enabled=False), (1, []))

    def test_completed_pair_needs_both_markers_and_no_dump(self):
        sub = [sys.executable, "-c", "print('received')"]
        pub = [sys.executable, "-c", "print('sent')"]
        self.assertEqual(self.run_pair(sub, pub, 30), (0, []))
        self.assertEqual(self.run_pair(sub, sub, 30), (1, []))


class OverdueTests(unittest.TestCase):
    """Marker deadlines and explicit failures count as overdue, like wait() timeouts."""

    def stop_count(self, setup) -> int:
        with tempfile.TemporaryDirectory() as tmp, \
                patch.dict(os.environ, {_common.STUCK_STACKS_ENV: "1"}), patch("_common.dump_stacks") as dump:
            proc = LiveProcess(SLEEPER, log_path=Path(tmp) / "p.log")
            setup(proc)
            proc.stop(grace=5)
            return dump.call_count

    def test_marker_timeout_dumps(self):
        self.assertEqual(self.stop_count(lambda p: self.assertFalse(p.wait_for_output("never", 0.2))), 1)

    def test_mark_overdue_dumps(self):
        self.assertEqual(self.stop_count(lambda p: p.mark_overdue()), 1)

    def test_marker_found(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = LiveProcess([sys.executable, "-c", "print('ready', flush=True); import time; time.sleep(60)"],
                               log_path=Path(tmp) / "p.log")
            self.assertTrue(proc.wait_for_output("ready", 30))
            proc.stop(grace=5)


class StackDumpCommandTests(unittest.TestCase):
    def test_java_uses_jstack_beside_java(self):
        with tempfile.TemporaryDirectory() as tmp:
            java = Path(tmp) / "java"
            (Path(tmp) / "jstack").touch()
            self.assertEqual(_common._stack_dump_cmd(42, [str(java), "-cp", "x", "Main"]),
                             [str(Path(tmp) / "jstack"), "-l", "42"])

    def test_native_debuggers(self):
        with patch("_common.shutil.which", return_value="/usr/bin/tool"), patch.dict(os.environ, {}, clear=False):
            os.environ.pop("ZZDDS_TEST_DEBUGGER", None)
            with patch("_common.sys.platform", "linux"):
                cmd = _common._stack_dump_cmd(7, ["/bin/app"])
                self.assertEqual(cmd[:4], ["gdb", "--batch", "-p", "7"])
                self.assertIn("thread apply all backtrace", cmd)
            with patch("_common.sys.platform", "darwin"):
                self.assertEqual(_common._stack_dump_cmd(7, ["/bin/app"]), ["lldb", "--batch", "-p", "7", "-o", "bt all"])
            with patch("_common.sys.platform", "win32"):
                self.assertIsNone(_common._stack_dump_cmd(7, ["C:/app.exe"]))

    def test_missing_debugger(self):
        with patch("_common.shutil.which", return_value=None), patch("_common.sys.platform", "linux"):
            self.assertIsNone(_common._stack_dump_cmd(7, ["/bin/app"]))


class MetaFileTests(unittest.TestCase):
    def test_meta_written_at_start(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = LiveProcess(SLEEPER, log_path=Path(tmp) / "p.log")
            meta = (Path(tmp) / "p.log.meta").read_text()
            self.assertIn("started_utc:", meta)
            self.assertNotIn("stopped_utc:", meta)
            proc.stop(grace=5)
            self.assertIn("stopped_externally: true", (Path(tmp) / "p.log.meta").read_text())

    def test_meta_records_times_and_outcome(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "sub.log"
            proc = LiveProcess([sys.executable, "-c", "pass"], log_path=log)
            proc.wait(30)
            proc.stop()
            meta = (Path(tmp) / "sub.log.meta").read_text()
            for key in ("cmd:", "pid:", "started_utc:", "stopped_utc:", "returncode: 0", "stopped_externally: false"):
                self.assertIn(key, meta)

    def test_meta_records_exit_time_not_stop_time(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "sub.log"
            proc = LiveProcess([sys.executable, "-c", "pass"], log_path=log)
            proc.wait(30)
            time.sleep(0.2)  # the process is long gone when stop() runs
            proc.stop()
            fields = dict(line.split(": ", 1) for line in (Path(tmp) / "sub.log.meta").read_text().splitlines())
            self.assertLess(fields["exited_utc"], fields["stopped_utc"])


if __name__ == "__main__":
    unittest.main()
