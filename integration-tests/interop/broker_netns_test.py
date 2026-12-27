#!/usr/bin/env python3
"""Run the broker and both clients on a private Linux LAN (docs/testing.md)."""
from contextlib import contextmanager
import os
import socket
import subprocess
import unittest

import broker_process_test as cases


def ip(*args):
    subprocess.run(["ip", *args], check=True, timeout=10)


def namespace():
    os.unshare(os.CLONE_NEWNET)
    fd = os.open("/proc/self/ns/net", os.O_RDONLY)
    unittest.addModuleCleanup(os.close, fd)
    return fd


def ipv4(host):
    return f"192.0.2.{host}"


def ipv6(host):
    return f"fd57::{host}"


def setUpModule():
    original = os.open("/proc/self/ns/net", os.O_RDONLY)
    unittest.addModuleCleanup(os.close, original)
    unittest.addModuleCleanup(os.setns, original, os.CLONE_NEWNET)
    # Each descriptor pins one otherwise anonymous namespace. Create the
    # switch last so all ip commands run outside the machine's own network.
    global hosts, switch
    hosts = {i: namespace() for i in (1, 2, 3)}
    switch = namespace()
    ip("link", "add", "lan", "type", "bridge")
    ip("link", "set", "lan", "up")
    for i, fd in hosts.items():
        port = f"port{i}"
        # Create the cable from the guest end and put its other end in
        # this process's bridge namespace. No named mounts or host routes.
        subprocess.run(["nsenter", f"--net=/proc/self/fd/{fd}", "ip", "link", "add",
                        "eth0", "type", "veth", "peer", "name", port, "netns", str(os.getpid())],
                       pass_fds=(fd,), check=True, timeout=10)
        ip("link", "set", port, "master", "lan")
        ip("link", "set", port, "up")
        with host(i):
            ip("link", "set", "lo", "up")
            ip("link", "set", "eth0", "up")
            ip("addr", "add", ipv4(i) + "/24", "dev", "eth0")
            ip("-6", "addr", "add", ipv6(i) + "/64", "dev", "eth0", "nodad")


@contextmanager
def host(i):
    os.setns(hosts[i], os.CLONE_NEWNET)
    try:
        yield
    finally:
        os.setns(switch, os.CLONE_NEWNET)


class Lan:
    def broker_address(self, protocol, family):
        with host(1):
            return cases.listener(protocol, family, ipv6(1) if family == socket.AF_INET6 else ipv4(1))

    def start(self, name, *command):
        role = {"broker": 1, "replacement": 1, "subscriber": 2, "wrong-tag": 2, "publisher": 3}
        with host(role[name]):
            return super().start(name, *command)

    def peer_host4(self, participant):
        return ipv4(2 + participant)

    def peer_host6(self, participant):
        return ipv6(2 + participant)


class BrokerPartition(Lan, cases.RecoveryTests, cases.BrokerCase):
    """Keep all processes and interfaces up, isolating only the broker."""

    def disconnect(self, broker):
        ip("link", "set", "port1", "nomaster")
        self.addCleanup(self.restore_link)
        self.isolated = True

    def restore_link(self):
        if self.isolated:
            ip("link", "set", "port1", "master", "lan")
            self.isolated = False

    def reconnect(self, broker, address):
        self.assertIsNone(broker.poll())
        self.restore_link()
        return broker


class UdpLan(Lan, cases.UdpData):
    pass


class Tcp4Lan(UdpLan):
    data_config = cases.Tcp4Data.data_config


class Tcp6Lan(UdpLan):
    data_config = cases.Tcp6Data.data_config


class Udp6Lan(Lan, cases.Delivery6Tests, cases.BrokerCase):
    # The private LAN always provides non-loopback IPv6 addresses.
    data_config = cases.Udp6Data.data_config


if __name__ == "__main__":
    unittest.main(verbosity=2)
