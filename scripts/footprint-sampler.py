#!/usr/bin/env python3
"""Sample the memory footprint of Parley and its capture helper to a CSV (docs/profiling.md).

Standard library only, no network. Reads `footprint` (phys_footprint and its peak, the number Activity Monitor's
"Memory" column and jetsam use) for each process every N seconds, and on request `vmmap --summary` once at the start
and once at the end. It reads process memory only: nothing about any recording, and nothing is sent anywhere.

    python3 scripts/footprint-sampler.py                       # every 5 s until Ctrl-C, CSV under /tmp
    python3 scripts/footprint-sampler.py -i 2 -d 1800 -o run.csv  # every 2 s for 30 min
    python3 scripts/footprint-sampler.py --vmmap               # plus vmmap summaries at the start and the end
    python3 scripts/footprint-sampler.py --thermal             # plus the thermal state and Low Power Mode per sample

The summary at the end: per process, the idle footprint (the median of the samples in the lowest decile), the peak
seen in the samples, the kernel's own lifetime peak (phys_footprint_peak) and the sample it was first exceeded in.
A process that is not running (the helper exits when idle) is recorded as empty cells, not as zero.
"""
from __future__ import annotations

import argparse
import csv
import datetime as dt
import json
import os
import signal
import statistics
import subprocess
import sys
import tempfile
import time

PROCESSES = {
    "parley": ["Parley"],
    "helper": ["audio-capture-helper-xpc"],
}


def pids_of(names: list[str]) -> list[int]:
    pids: list[int] = []
    for name in names:
        result = subprocess.run(["/usr/bin/pgrep", "-x", name], capture_output=True, text=True)
        pids += [int(p) for p in result.stdout.split()]
    return sorted(set(pids))


def footprint(pid: int) -> tuple[int, int] | None:
    """(phys_footprint, phys_footprint_peak) in bytes, or None when the process is gone or unreadable."""
    with tempfile.NamedTemporaryFile(suffix=".json") as out:
        result = subprocess.run(["/usr/bin/footprint", "-p", str(pid), "--noCategories", "-j", out.name],
                                capture_output=True, text=True)
        if result.returncode != 0:
            return None
        try:
            data = json.load(open(out.name))
            proc = data["processes"][0]
            aux = proc.get("auxiliary", {})
            return int(aux.get("phys_footprint", proc["footprint"])), int(aux.get("phys_footprint_peak", 0))
        except (OSError, ValueError, KeyError, IndexError):
            return None


def vmmap_summary(pid: int) -> str:
    result = subprocess.run(["/usr/bin/vmmap", "--summary", str(pid)], capture_output=True, text=True)
    return result.stdout if result.returncode == 0 else result.stderr


def thermal_state() -> tuple[str, str]:
    """The thermal warning level and the power mode, from `pmset` (no root needed). The app itself reads
    `ProcessInfo.thermalState`, which this approximates: Parley logs every change it sees (docs/profiling.md)."""
    therm = subprocess.run(["/usr/bin/pmset", "-g", "therm"], capture_output=True, text=True).stdout
    # "No thermal warning level has been recorded" is the cool state; otherwise the levels pmset reports, joined.
    levels = [line.strip().replace(" ", "") for line in therm.splitlines()
              if "=" in line and ("Warning" in line or "Speed_Limit" in line or "Level" in line)]
    level = ";".join(levels) if levels else "none"
    power = subprocess.run(["/usr/bin/pmset", "-g"], capture_output=True, text=True).stdout
    # `powermode` (macOS 14+: 0 automatic, 1 low power, 2 high power) or the older `lowpowermode`.
    low_power = next((line.split()[-1] for line in power.splitlines()
                      if line.strip().split()[:1] in (["powermode"], ["lowpowermode"])), "")
    return level, low_power


def mib(value: int | None) -> str:
    return "" if value is None else f"{value / 1048576:.1f}"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-i", "--interval", type=float, default=5.0, help="seconds between samples (default 5)")
    parser.add_argument("-d", "--duration", type=float, default=0.0, help="stop after this many seconds (default: Ctrl-C)")
    parser.add_argument("-o", "--output", help="CSV path (default: a timestamped file in the temp folder)")
    parser.add_argument("--vmmap", action="store_true", help="write vmmap --summary at the start and the end beside the CSV")
    parser.add_argument("--thermal", action="store_true", help="record the thermal level and Low Power Mode per sample")
    args = parser.parse_args()
    if args.interval <= 0:
        parser.error("--interval must be positive")

    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    output = args.output or os.path.join(tempfile.gettempdir(), f"parley-footprint-{stamp}.csv")
    stop = {"now": False}
    signal.signal(signal.SIGINT, lambda *_: stop.update(now=True))
    signal.signal(signal.SIGTERM, lambda *_: stop.update(now=True))

    def snapshot_vmmap(label: str) -> None:
        for role, names in PROCESSES.items():
            for pid in pids_of(names):
                path = f"{os.path.splitext(output)[0]}-vmmap-{role}-{pid}-{label}.txt"
                with open(path, "w") as handle:
                    handle.write(vmmap_summary(pid))
                print(f"vmmap {label}: {path}", file=sys.stderr)

    if args.vmmap:
        snapshot_vmmap("start")

    header = ["time", "elapsed_s"]
    for role in PROCESSES:
        header += [f"{role}_pid", f"{role}_footprint_mib", f"{role}_peak_mib"]
    if args.thermal:
        header += ["thermal_warning", "power_mode"]
    samples: dict[str, list[float]] = {role: [] for role in PROCESSES}
    lifetime_peak: dict[str, float] = {}
    started = time.monotonic()
    print(f"sampling every {args.interval:g} s into {output} (Ctrl-C to stop)", file=sys.stderr)
    with open(output, "w", newline="") as handle:
        writer = csv.writer(handle)
        writer.writerow(header)
        while not stop["now"]:
            elapsed = time.monotonic() - started
            row: list[str] = [dt.datetime.now().isoformat(timespec="seconds"), f"{elapsed:.1f}"]
            for role, names in PROCESSES.items():
                pids = pids_of(names)
                pid = pids[0] if pids else None
                reading = footprint(pid) if pid else None
                row += [str(pid or ""), mib(reading[0] if reading else None), mib(reading[1] if reading else None)]
                if reading:
                    samples[role].append(reading[0] / 1048576)
                    lifetime_peak[role] = max(lifetime_peak.get(role, 0), reading[1] / 1048576)
            if args.thermal:
                row += list(thermal_state())
            writer.writerow(row)
            handle.flush()
            if args.duration and elapsed >= args.duration:
                break
            deadline = time.monotonic() + args.interval
            while not stop["now"] and time.monotonic() < deadline:
                time.sleep(min(0.2, args.interval))

    if args.vmmap:
        snapshot_vmmap("end")

    print(f"\n{output}", file=sys.stderr)
    for role, values in samples.items():
        if not values:
            print(f"{role}: not running during the sampling", file=sys.stderr)
            continue
        ordered = sorted(values)
        low = ordered[: max(1, len(ordered) // 10)]
        print(f"{role}: {len(values)} samples, idle ~{statistics.median(low):.0f} MiB, "
              f"peak seen {max(values):.0f} MiB, lifetime peak {lifetime_peak.get(role, 0):.0f} MiB, "
              f"median {statistics.median(values):.0f} MiB", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
