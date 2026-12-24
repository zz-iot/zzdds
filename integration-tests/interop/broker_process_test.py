#!/usr/bin/env python3
"""Exercise standalone broker discovery with two independent Zig Shape clients.

Build the broker and Shape example first (docs/testing.md). The address matrix
selects discovery transports only. User samples travel directly between peers.
"""
from __future__ import annotations

import errno
import re
import secrets
import socket
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "examples"))
from _common import LiveProcess

BROKER = ROOT / "zig-out/bin/zzdds-broker"
SHAPE = ROOT / "examples/zig/shape/zig-out/bin/shape_main"
DOMAIN = 57


def listener(protocol: str, family: int) -> str:
    host = "::1" if family == socket.AF_INET6 else "127.0.0.1"
    kind = socket.SOCK_STREAM if protocol == "tcp" else socket.SOCK_DGRAM
    with socket.socket(family, kind) as probe:
        probe.bind((host, 0))
        port = probe.getsockname()[1]
    literal = f"[{host}]" if family == socket.AF_INET6 else host
    return f"{protocol}://{literal}:{port}"


@unittest.skipIf(sys.platform == "win32", "requires POSIX SIGINT shutdown")
class BrokerProcesses(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.tag = "broker-" + secrets.token_hex(6)
        self.children = {}
        self.addCleanup(self.stop_children)

    def start(self, name, *command):
        child = LiveProcess(list(map(str, command)), cwd=self.directory,
                            log_path=self.directory / f"{name}.log")
        self.children[name] = child
        return child

    def stop_children(self):
        # Stop the broker last so client shutdown still has discovery service.
        for child in reversed(self.children.values()):
            child.stop()

    def ready(self, child, text):
        self.assertTrue(child.wait_for_output(text, timeout=15), f"missing {text!r}")
        self.assertIsNone(child.poll(), f"premature exit after {text!r}")

    def config(self, address, tag, timeout_ms=10000):
        path = self.directory / f"{tag}.toml"
        path.write_text(f"""[default_participant_config.domain]
tag = "{tag}"
[default_participant_config.discovery]
kind = "DISCOVERY_BROKER"
peer_discovery_enabled = false
multicast_enabled = false
[default_participant_config.discovery.broker]
addresses = ["{address}"]
startup = "BROKER_REQUIRE_READY"
[default_participant_config.discovery.broker.bootstrap]
startup_timeout_ms = {timeout_ms}
""")
        return path

    def exercise(self, protocol, family):
        try:
            address = listener(protocol, family)
        except OSError as exc:
            if family == socket.AF_INET6 and exc.errno in (errno.EAFNOSUPPORT, errno.EADDRNOTAVAIL):
                self.skipTest(f"IPv6 loopback unavailable: {exc}")
            raise
        config = self.directory / "broker.toml"
        config.write_text(f'listen = "{address}"\ndomain_id = {DOMAIN}\ndomain_tag = "{self.tag}"\n')
        broker = self.start("broker", BROKER, "--config", config)
        self.ready(broker, f"listening on {address} ")

        # Same domain, different tag. REQUIRE_READY must fail before the
        # application can create endpoints. Keep this client finite even
        # if a regression lets it through.
        other = self.config(address, "other", timeout_ms=1000)
        rejected = self.start("wrong-tag", SHAPE, "-S", "-d", DOMAIN, "--config", other, "-i", 1)
        self.assertEqual(rejected.wait(10), 1)
        self.assertIn("BROKER_REQUIRE_READY", rejected.log_text())
        self.assertIn("failed to create participant", rejected.log_text())
        self.assertNotIn("Create reader", rejected.log_text())

        args = ["-d", DOMAIN, "--config", self.config(address, self.tag)]
        sub = self.start("subscriber", SHAPE, "-S", *args)
        self.ready(sub, "Create reader for topic: Square")
        pub = self.start("publisher", SHAPE, "-P", *args)
        self.ready(pub, "matched readers 1")
        self.ready(sub, "[20]")
        # Instance state notifications contain the key too. Require valid
        # Shape coordinates and size on a subscriber sample.
        self.assertRegex(sub.log_text(), re.compile(r"^Square\s+BLUE\s+\d{3} \d{3} \[20\]$", re.M))
        for child in (pub, sub, broker):
            self.assertIsNone(child.poll())
            self.assertEqual(child.stop(), 0)
            self.assertNotIn("FAIL:", child.log_text())
        # Reconnection can increase the cumulative count.
        stopped = re.search(r"stopped, (\d+) sessions confirmed", broker.log_text())
        self.assertIsNotNone(stopped)
        self.assertGreaterEqual(int(stopped[1]), 2)

    def check_transport(self, protocol, family):
        try:
            self.exercise(protocol, family)
        except unittest.SkipTest:
            raise
        except Exception:
            for name, child in self.children.items():
                print(f"--- {name} (exit {child.poll()}) ---\n{child.log_text()[-4096:]}", file=sys.stderr)
            raise

    def test_tcp4(self):
        self.check_transport("tcp", socket.AF_INET)

    def test_udp4(self):
        self.check_transport("udp", socket.AF_INET)

    def test_tcp6(self):
        self.check_transport("tcp", socket.AF_INET6)

    def test_udp6(self):
        self.check_transport("udp", socket.AF_INET6)


if __name__ == "__main__":
    unittest.main(verbosity=2)
