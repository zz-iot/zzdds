#!/usr/bin/env python3
"""Runs perf/zig/transport-bench over UDP, TCP and shared memory, and
tabulates latency, throughput and messages per sample. See perf/README.md.

    perf/run_transport_bench.py --build
    perf/run_transport_bench.py --transports tcp shmem --sizes 64 65536 --json after.json
    perf/run_transport_bench.py --compare before.json after.json

Each measurement runs one writer process and one reader process on this
host, each in a directory whose zzdds.toml picks the transport.
"""

import argparse
import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
BENCH_DIR = HERE / "zig" / "transport-bench"
EXE = BENCH_DIR / "zig-out" / "bin" / ("transport_bench.exe" if os.name == "nt" else "transport_bench")

CONFIGS = {
    "udp": "",
    "tcp": '[default_participant_config.transport.tcp]\nenabled = true\nbind_address = "127.0.0.1"\n',
    "shmem": "[default_participant_config.transport.shmem]\nenabled = true\n",
}

SIZES = [64, 1024, 16384, 65536, 262144, 1048576]
TIMEOUT_S = 300


def counts(size):
    """(latency round trips, latency warm-up, throughput samples, throughput warm-up)."""
    if size <= 16384:
        return 2000, 100, 10000 if size > 1024 else 20000, 200
    if size <= 262144:
        return 500, 50, max(800, 200 * 1048576 // size // 4), 50
    return 200, 20, 1000, 20


RESULT = re.compile(r"^RESULT (\w+) (.*)$", re.M)


def parse(out, role):
    for m in RESULT.finditer(out):
        if m.group(1) == role:
            return {k: float(v) for k, v in (kv.split("=") for kv in m.group(2).split())}
    fail = re.search(r"^FAIL: .*$", out, re.M)
    raise RuntimeError(f"{role}: no result" + (f" ({fail.group(0)})" if fail else ""))


def run_pair(workdir, domain, partner, main, extra):
    args = ["-d", str(domain)] + extra
    with open(workdir / f"{partner}.log", "w+") as plog:
        p = subprocess.Popen([str(EXE), partner] + args, cwd=workdir, stdout=plog, stderr=subprocess.STDOUT)
        try:
            m = subprocess.run([str(EXE), main] + args, cwd=workdir, capture_output=True, text=True, timeout=TIMEOUT_S)
            p.wait(timeout=30)
        finally:
            if p.poll() is None:
                p.kill()
        plog.seek(0)
        partner_out = plog.read()
    out = m.stdout + m.stderr
    return parse(out, main), parse(partner_out, partner)


def measure(transport, size, domain, repeat, root):
    workdir = root / transport
    workdir.mkdir(exist_ok=True)
    (workdir / "zzdds.toml").write_text(CONFIGS[transport])
    lat_n, lat_w, thr_n, thr_w = counts(size)
    lat, thr = [], []
    for r in range(repeat):
        ping, pong = run_pair(workdir, domain + 2 * r, "pong", "ping", ["-s", str(size), "-n", str(lat_n), "-w", str(lat_w)])
        lat.append({"p50_us": ping["p50_us"], "p99_us": ping["p99_us"],
                    "msgs_per_sample": (ping["msgs"] + pong["msgs"]) / (2 * lat_n)})
        flood, sink = run_pair(workdir, domain + 2 * r + 1, "sink", "flood", ["-s", str(size), "-n", str(thr_n), "-w", str(thr_w)])
        thr.append({"mib_per_s": flood["mib_per_s"], "samples_per_s": flood["samples_per_s"],
                    "msgs_per_sample": flood["msgs"] / thr_n + sink["msgs"] / sink["n"]})

    def med(rows, key):
        return statistics.median(row[key] for row in rows)

    return {
        "latency": {k: med(lat, k) for k in lat[0]},
        "throughput": {k: med(thr, k) for k in thr[0]},
    }


def human(size):
    return f"{size // 1048576} MiB" if size >= 1048576 else f"{size // 1024} KiB" if size >= 1024 else f"{size} B"


def tables(results):
    transports = list(results)
    sizes = sorted({int(s) for t in transports for s in results[t]})
    lines = ["Latency, round trip: p50 / p99 in us (messages per sample)", "",
             "| Size | " + " | ".join(transports) + " |", "|---" * (len(transports) + 1) + "|"]
    for s in sizes:
        cells = []
        for t in transports:
            r = results[t].get(str(s))
            cells.append("" if r is None else "{p50_us:.0f} / {p99_us:.0f} ({msgs_per_sample:.2f})".format(**r["latency"]))
        lines.append(f"| {human(s)} | " + " | ".join(cells) + " |")
    lines += ["", "Throughput: MiB/s, samples/s (messages per sample)", "",
              "| Size | " + " | ".join(transports) + " |", "|---" * (len(transports) + 1) + "|"]
    for s in sizes:
        cells = []
        for t in transports:
            r = results[t].get(str(s))
            cells.append("" if r is None else "{mib_per_s:.1f}, {samples_per_s:.0f} ({msgs_per_sample:.2f})".format(**r["throughput"]))
        lines.append(f"| {human(s)} | " + " | ".join(cells) + " |")
    return "\n".join(lines)


def compare(before, after):
    lines = ["| Transport | Size | p50 us | p99 us | MiB/s | msgs/sample (latency) | msgs/sample (throughput) |",
             "|---|---|---|---|---|---|---|"]
    for t in after:
        for s in sorted(after[t], key=int):
            if str(s) not in before.get(t, {}):
                continue
            b, a = before[t][s], after[t][s]

            def pair(kind, key, fmt):
                return f"{fmt.format(b[kind][key])} -> {fmt.format(a[kind][key])}"

            lines.append(f"| {t} | {human(int(s))} | {pair('latency', 'p50_us', '{:.0f}')} | {pair('latency', 'p99_us', '{:.0f}')} | "
                         f"{pair('throughput', 'mib_per_s', '{:.1f}')} | {pair('latency', 'msgs_per_sample', '{:.2f}')} | "
                         f"{pair('throughput', 'msgs_per_sample', '{:.2f}')} |")
    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--build", action="store_true", help="build the benchmark (ReleaseFast) first")
    ap.add_argument("--transports", nargs="+", default=list(CONFIGS), choices=list(CONFIGS))
    ap.add_argument("--sizes", nargs="+", type=int, default=SIZES)
    ap.add_argument("--repeat", type=int, default=3, help="runs per measurement; the median is reported")
    ap.add_argument("--domain", type=int, default=60, help="first domain ID; each run takes the next")
    ap.add_argument("--json", type=Path, help="also write the results here")
    ap.add_argument("--compare", nargs=2, type=Path, metavar=("BEFORE", "AFTER"), help="compare two --json files and exit")
    args = ap.parse_args()

    if args.compare:
        before, after = (json.loads(p.read_text()) for p in args.compare)
        print(compare(before, after))
        return 0
    if args.build:
        zig = os.environ.get("ZIG", "zig")
        subprocess.run([zig, "build", "-Doptimize=ReleaseFast"], cwd=BENCH_DIR, check=True)
    if not EXE.exists():
        sys.exit(f"{EXE} not built: pass --build")

    results = {}
    domain = args.domain
    with tempfile.TemporaryDirectory(prefix="zzdds-bench-") as tmp:
        for t in args.transports:
            results[t] = {}
            for s in args.sizes:
                print(f"{t} {human(s)} ...", file=sys.stderr, flush=True)
                results[t][str(s)] = measure(t, s, domain, args.repeat, Path(tmp))
                domain = 60 + (domain - 60 + 2 * args.repeat) % 160
    print(tables(results))
    if args.json:
        args.json.write_text(json.dumps(results, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
