#!/usr/bin/env python3
"""Exercise standalone broker discovery with two independent Zig Shape clients.

Build the broker and Shape example first (docs/testing.md). Each data transport
runs independently of the listener chosen for broker discovery.
"""
from __future__ import annotations

import errno
import os
import re
import secrets
import socket
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "examples"))
from _common import LiveProcess

BROKER = ROOT / "zig-out/bin/zzdds-broker"
SHAPE = ROOT / "examples/zig/shape/zig-out/bin/shape_main"
DOMAIN = 57
LEASE_MS = 4000
SAMPLE = re.compile(r"^Square +BLUE +[0-9]{3} [0-9]{3} \[([0-9]+)\]$", re.M)
STATUS = re.compile(r"^Discovery ready=(true|false) session=(true|false) matches=(\d+) total=(\d+)$", re.M)


def listener(protocol: str, family: int, host: str) -> str:
    kind = socket.SOCK_STREAM if protocol == "tcp" else socket.SOCK_DGRAM
    with socket.socket(family, kind) as probe:
        probe.bind((host, 0))
        port = probe.getsockname()[1]
    literal = f"[{host}]" if family == socket.AF_INET6 else host
    return f"{protocol}://{literal}:{port}"


@unittest.skipIf(sys.platform == "win32", "requires POSIX SIGINT shutdown")
class BrokerCase(unittest.TestCase):
    data_config = ""

    def broker_address(self, protocol, family):
        try:
            return listener(protocol, family, "::1" if family == socket.AF_INET6 else "127.0.0.1")
        except OSError as exc:
            if family == socket.AF_INET6 and exc.errno in (errno.EAFNOSUPPORT, errno.EADDRNOTAVAIL):
                self.skipTest(f"IPv6 loopback unavailable: {exc}")
            raise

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
        # Fallback cleanup for failures, including partially started cases.
        for child in reversed(self.children.values()):
            child.stop()

    def ready(self, child, text):
        self.assertTrue(child.wait_for_output(text, timeout=15), f"missing {text!r}")
        self.assertIsNone(child.poll(), f"premature exit after {text!r}")

    def peer_host4(self, participant):
        return "127.0.0.1"

    def peer_host6(self, participant):
        return "::1"

    def config(self, address, tag, participant, timeout_ms=10000, *, recovery=False, hybrid=False):
        name = f"{tag}-{participant}"
        path = self.directory / f"{name}.toml"
        text = f"""[default_participant_config.domain]
tag = "{tag}"
[default_participant_config.discovery]
kind = "DISCOVERY_BROKER"
peer_discovery_enabled = {str(hybrid).lower()}
multicast_enabled = false
[default_participant_config.discovery.broker]
addresses = ["{address}"]
startup = "BROKER_REQUIRE_READY"
[default_participant_config.discovery.broker.bootstrap]
startup_timeout_ms = {timeout_ms}
"""
        if recovery:
            text += f"""attempt_timeout_ms = 500
retry_min_delay_ms = 100
retry_max_delay_ms = 500
[default_participant_config.participant]
lease_duration_ms = {LEASE_MS}
announcement_period_ms = 300
"""
        if hybrid:
            # Seed each side directly at the other's RTPS metatraffic port.
            other = 1 - participant
            port = 7400 + 250 * DOMAIN + 10 + 2 * other
            text += f"""
[default_participant_config.transport.udp]
participant_id = {participant}
initial_peers = ["{self.peer_host4(other)}:{port}"]
"""
        path.write_text(text + self.data_config.format(
            ipv4=self.peer_host4(participant), ipv6=self.peer_host6(participant)))
        return path

    def launch_broker(self, address, name="broker"):
        config = self.directory / "broker.toml"
        config.write_text(f'listen = "{address}"\ndomain_id = {DOMAIN}\ndomain_tag = "{self.tag}"\n')
        broker = self.start(name, BROKER, "--config", config)
        self.ready(broker, f"listening on {address} ")
        return broker

    def finish(self, pub, sub, broker):
        for child in (pub, sub, broker):
            self.assertIsNone(child.poll())
            self.assertEqual(child.stop(), 0)
            self.assertNotIn("FAIL:", child.log_text())
        # Reconnection can increase the cumulative count.
        stopped = re.search(r"stopped, (\d+) sessions confirmed", broker.log_text())
        self.assertIsNotNone(stopped)
        self.assertGreaterEqual(int(stopped[1]), 2)

    def exercise(self, protocol, family):
        address = self.broker_address(protocol, family)
        broker = self.launch_broker(address)

        # Same domain, different tag. REQUIRE_READY must fail before the
        # application can create endpoints. Keep this client finite even
        # if a regression lets it through.
        other = self.config(address, "other", 0, timeout_ms=1000)
        rejected = self.start("wrong-tag", SHAPE, "-S", "-d", DOMAIN, "--config", other, "-i", 1)
        self.assertEqual(rejected.wait(10), 1)
        self.assertIn("BROKER_REQUIRE_READY", rejected.log_text())
        self.assertIn("failed to create participant", rejected.log_text())
        self.assertNotIn("Create reader", rejected.log_text())

        args = ["-d", DOMAIN, "--config"]
        sub = self.start("subscriber", SHAPE, "-S", *args, self.config(address, self.tag, 0))
        self.ready(sub, "Create reader for topic: Square")
        pub = self.start("publisher", SHAPE, "-P", *args, self.config(address, self.tag, 1))
        self.ready(pub, "matched readers 1")
        self.ready(sub, "[20]")
        # Instance state notifications contain the key too. Require valid
        # Shape coordinates and size on a subscriber sample.
        self.assertRegex(sub.log_text(), SAMPLE)
        self.finish(pub, sub, broker)

    def wait_until(self, description, clients, condition, timeout=18):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for child in clients:
                self.assertIsNone(child.poll(), f"client exited waiting for {description}")
            if condition():
                return
            time.sleep(0.05)
        self.fail(f"timed out waiting for {description}")

    @staticmethod
    def latest(child):
        # -z 0 makes shapesize a sequence number, also printed by -w.
        return max(map(int, SAMPLE.findall(child.log_text())), default=0)

    def disconnect(self, broker):
        self.assertEqual(broker.stop(), 0)

    def reconnect(self, broker, address):
        return self.launch_broker(address, "replacement")

    def recovery(self, protocol, hybrid):
        address = self.broker_address(protocol, socket.AF_INET)
        broker = self.launch_broker(address)
        args = ["-d", DOMAIN, "--report-discovery", "--config"]
        sub_config = self.config(address, self.tag, 0, recovery=True, hybrid=hybrid)
        pub_config = self.config(address, self.tag, 1, recovery=True, hybrid=hybrid)
        sub = self.start("subscriber", SHAPE, "-S", *args, sub_config)
        self.ready(sub, "Create reader for topic: Square")
        pub = self.start("publisher", SHAPE, "-P", "-w", "-z", 0, *args, pub_config)
        clients = (pub, sub)

        def both(connected, matches, total):
            # At these checkpoints readiness and session presence agree.
            # During recovery a session can exist before the view is ready.
            flag = str(connected).lower()
            expected = (flag, flag, str(matches), str(total))
            return all(STATUS.findall(child.log_text())[-1:] == [expected] for child in clients)

        def delivery():
            # A write could be in flight before its log line is visible.
            # Require a later sample even in that case.
            watermark = self.latest(pub)
            self.wait_until("new sample", clients, lambda: self.latest(sub) > watermark + 1)

        self.wait_until("initial matches and broker readiness", clients, lambda: both(True, 1, 1))
        delivery()
        self.assertIsNone(broker.poll())
        self.disconnect(broker)
        stopped = time.monotonic()
        delivery()
        if hybrid:
            # Wait past even a full participant lease. A transient rematch
            # would increment total_count, including between status polls.
            self.wait_until("direct discovery beyond lease", clients, lambda: (
                time.monotonic() > stopped + LEASE_MS / 1000 + 1 and both(False, 1, 1)))
            delivery()
        else:
            self.wait_until("expired broker-only matches", clients, lambda: both(False, 0, 1))
            last = self.latest(pub)
            self.wait_until("writes while unmatched", clients, lambda: self.latest(pub) >= last + 10)
            self.assertLessEqual(self.latest(sub), last)

        recovered = self.reconnect(broker, address)
        total = 1 if hybrid else 2
        self.wait_until("recovered sessions and matches", clients, lambda: both(True, 1, total))
        delivery()
        self.assertTrue(both(True, 1, total))
        self.finish(pub, sub, recovered)

    def check(self, scenario, *args):
        try:
            scenario(*args)
        except unittest.SkipTest:
            raise
        except Exception:
            for name, child in self.children.items():
                for status in STATUS.finditer(child.log_text()):
                    print(f"{name}: {status[0]}", file=sys.stderr)
                print(f"--- {name} (exit {child.poll()}) ---\n{child.log_text()[-4096:]}", file=sys.stderr)
            raise


class RecoveryTests:
    def test_tcp_recovery(self):
        self.check(self.recovery, "tcp", False)

    def test_udp_recovery(self):
        self.check(self.recovery, "udp", False)

    def test_udp_hybrid_continuity(self):
        self.check(self.recovery, "udp", True)

    def test_tcp_hybrid_continuity(self):
        self.check(self.recovery, "tcp", True)


class Delivery6Tests:
    def test_tcp6(self):
        self.check(self.exercise, "tcp", socket.AF_INET6)

    def test_udp6(self):
        self.check(self.exercise, "udp", socket.AF_INET6)


class UdpData(Delivery6Tests, RecoveryTests, BrokerCase):
    """Default UDP data. The TCP subclasses repeat these cases with their own data listeners."""

    def test_tcp4(self):
        self.check(self.exercise, "tcp", socket.AF_INET)

    def test_udp4(self):
        self.check(self.exercise, "udp", socket.AF_INET)


class Tcp4Data(UdpData):
    data_config = """
[default_participant_config.transport.tcp]
enabled = true
bind_address = "{ipv4}"
"""


class Tcp6Data(UdpData):
    data_config = """
[default_participant_config.transport.tcp]
enabled = true
bind_address = "{ipv6}"
"""

    def setUp(self):
        # Even an IPv4 broker needs IPv6 loopback for these clients.
        self.broker_address("tcp", socket.AF_INET6)
        super().setUp()


@unittest.skipUnless(os.getenv("ZZDDS_TEST_UDP6") == "1",
                     "IPv6-only UDP needs an advertised non-loopback IPv6 address")
class Udp6Data(Delivery6Tests, BrokerCase):
    data_config = """
[default_participant_config.transport.udp]
ipv4_enabled = false
"""


if __name__ == "__main__":
    unittest.main(verbosity=2)
