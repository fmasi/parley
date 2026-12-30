#!/usr/bin/env python3
"""Measure the memory of one headless `Parley transcribe` run, per pipeline stage (docs/benchmarks/memory-fit.md).

Standard library only, no network. Runs the given command under `/usr/bin/time -l` (the kernel's own lifetime peaks:
maximum resident set size and peak memory footprint), samples the process's `phys_footprint` with `footprint` every
`--interval` seconds, and follows Parley's unified log (`log stream`, subsystem eu.fmasi.parley) to tell which stage
each sample fell in. It reads process memory and Parley's stage log lines only. Never run it on a real recording: the
workflow and the doc use the public AMI fixture.

    python3 scripts/memory-fit.py --label default --out-dir out -- dist/Parley.app/Contents/MacOS/Parley \\
        transcribe -i fixtures/diarization/ES2004a.Mix-Headset.wav --output-dir out/default

Writes <out-dir>/<label>.csv (one row per sample), <label>.json (the summary) and prints a Markdown table; with
--summary FILE the table is appended to FILE too (the job summary on CI). Exits with the command's status.

Stages come from log lines the pipeline already writes (TranscriptionRunner, FluidAudioEngine, FluidAudioDiarizer,
VadSpeechMap). Diarization and VAD run concurrently on a stream, so they are one stage here. A stage whose marker did
not appear (the log stream could not start, or the line changed) is reported as `unknown`, never guessed.
"""
from __future__ import annotations

import argparse
import csv
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time

# (stage, regex the log line that starts it must match from its start), checked in order; the last match wins.
MARKERS = [
    ("asr-load", re.compile(r"Loading FluidAudio model \(Parakeet\) from cache")),
    ("asr", re.compile(r"Transcribing: .* with FluidAudio")),
    ("diarize+vad", re.compile(r"FluidAudio diarization starting")),
    ("diarize+vad", re.compile(r"Loading FluidAudio diarization models from cache")),
    ("diarize+vad", re.compile(r"Loading Silero VAD model from cache")),
    ("assemble", re.compile(r"(System|Mic)(-\d+)? transcription: \d+ segments")),
    ("assemble", re.compile(r"Total segments after merge")),
    ("done", re.compile(r"Transcription pipeline complete")),
]
# What proves which config a run used (ConfigManager, FluidAudioDiarizer): a run on the defaults is not the run asked for.
CONFIG_DEFAULTS = "Config not found or invalid, using defaults"
COMPUTE_UNITS = re.compile(r"computeUnits=(\w+)")
MIB = 1048576


def stage_of(message: str) -> str | None:
    found = None
    for stage, pattern in MARKERS:
        if pattern.match(message):
            found = stage
    return found


def footprint(pid: int) -> tuple[int, int] | None:
    """(phys_footprint, phys_footprint_peak) in bytes, or None when the process is gone or unreadable."""
    with tempfile.NamedTemporaryFile(suffix=".json") as out:
        result = subprocess.run(["/usr/bin/footprint", "-p", str(pid), "--noCategories", "-j", out.name],
                                capture_output=True, text=True)
        if result.returncode != 0:
            return None
        try:
            with open(out.name) as handle:
                data = json.load(handle)
            proc = data["processes"][0]
            aux = proc.get("auxiliary", {})
            return int(aux.get("phys_footprint", proc["footprint"])), int(aux.get("phys_footprint_peak", 0))
        except (OSError, ValueError, KeyError, IndexError):
            return None


def child_pid(parent: int, deadline: float) -> int | None:
    """The command's pid: the only child of `/usr/bin/time`."""
    while time.monotonic() < deadline:
        result = subprocess.run(["/usr/bin/pgrep", "-P", str(parent)], capture_output=True, text=True)
        pids = [int(p) for p in result.stdout.split()]
        if pids:
            return pids[0]
        time.sleep(0.05)
    return None


def parse_time_l(text: str) -> dict[str, int]:
    """The two lines of `/usr/bin/time -l` that matter, in bytes."""
    out: dict[str, int] = {}
    for key, pattern in (("max_rss", r"(\d+)\s+maximum resident set size"),
                         ("peak_footprint", r"(\d+)\s+peak memory footprint")):
        match = re.search(pattern, text)
        if match:
            out[key] = int(match.group(1))
    return out


class LogFollower:
    """`log stream` on Parley's subsystem; records (monotonic time, stage) for every marker line."""

    def __init__(self, image_path: str) -> None:
        self.image_path = image_path
        self.events: list[tuple[float, str]] = []
        self.compute_units: list[str] = []
        self.config_defaulted = False
        self.lock = threading.Lock()
        self.proc: subprocess.Popen[str] | None = None
        self.ready = threading.Event()

    def start(self) -> bool:
        try:
            self.proc = subprocess.Popen(
                ["/usr/bin/log", "stream", "--level", "info", "--style", "ndjson",
                 "--predicate", 'subsystem == "eu.fmasi.parley" AND processImagePath == "%s"' % self.image_path],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        except OSError:
            return False
        threading.Thread(target=self._read, daemon=True).start()
        # `log stream` prints a "Filtering the log data" header line once it is live.
        self.ready.wait(timeout=10)
        return self.proc.poll() is None

    def _read(self) -> None:
        assert self.proc and self.proc.stdout
        for line in self.proc.stdout:
            self.ready.set()
            try:
                message = json.loads(line).get("eventMessage", "")
            except ValueError:
                continue
            units = COMPUTE_UNITS.search(message)
            with self.lock:
                if units:
                    self.compute_units.append(units.group(1))
                if CONFIG_DEFAULTS in message:
                    self.config_defaulted = True
            stage = stage_of(message)
            if stage:
                with self.lock:
                    self.events.append((time.monotonic(), stage))

    def stage_at(self, moment: float) -> str:
        """Asked once the run is over, so a sample before the first marker is `startup` when any marker came."""
        with self.lock:
            current = "startup" if self.events else "unknown"
            for at, stage in self.events:
                if at <= moment:
                    current = stage
                else:
                    break
        return current

    def stop(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--label", required=True, help="name of this run (file names and the table's heading)")
    parser.add_argument("--out-dir", required=True, help="folder for the CSV and JSON")
    parser.add_argument("-i", "--interval", type=float, default=1.0, help="seconds between samples (default 1)")
    parser.add_argument("--expect-units", help="fail unless the diarizer logged exactly these computeUnits "
                        "(and the config was read, not defaulted)")
    parser.add_argument("--summary", help="append the Markdown table to this file (e.g. $GITHUB_STEP_SUMMARY)")
    parser.add_argument("command", nargs=argparse.REMAINDER, help="-- then the command to measure")
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("no command given (put it after --)")
    if args.interval <= 0:
        parser.error("--interval must be positive")
    os.makedirs(args.out_dir, exist_ok=True)

    # Only this binary's lines: the installed app, or another run, logs to the same subsystem.
    follower = LogFollower(os.path.realpath(command[0]))
    have_log = follower.start()
    if not have_log:
        print("memory-fit: log stream unavailable; every sample is stage 'unknown'", file=sys.stderr)

    started = time.monotonic()
    timed = subprocess.Popen(["/usr/bin/time", "-l", *command], stderr=subprocess.PIPE, text=True)
    stderr_chunks: list[str] = []
    reader = threading.Thread(target=lambda: stderr_chunks.append(timed.stderr.read() if timed.stderr else ""),
                              daemon=True)
    reader.start()
    pid = child_pid(timed.pid, time.monotonic() + 10)

    samples: list[dict[str, object]] = []
    while timed.poll() is None:
        reading = footprint(pid) if pid else None
        now = time.monotonic()
        if reading:
            samples.append({"at": now, "elapsed_s": round(now - started, 2),
                            "footprint_mib": round(reading[0] / MIB, 1), "peak_mib": round(reading[1] / MIB, 1)})
        deadline = now + args.interval
        while timed.poll() is None and time.monotonic() < deadline:
            time.sleep(0.05)
    status = timed.wait()
    wall = time.monotonic() - started
    reader.join(timeout=5)
    time.sleep(2)   # `log stream` delivers a moment late: let the last markers arrive before it stops
    follower.stop()
    for sample in samples:
        sample["stage"] = follower.stage_at(float(sample.pop("at")))
    stderr_text = "".join(stderr_chunks)
    # The command's own stderr (everything before /usr/bin/time's report) goes on to ours.
    report = list(re.finditer(r"^\s*[\d.]+ real\b", stderr_text, re.MULTILINE))
    sys.stderr.write(stderr_text[:report[-1].start()] if report else stderr_text)
    kernel = parse_time_l(stderr_text)

    with open(os.path.join(args.out_dir, f"{args.label}.csv"), "w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=["elapsed_s", "stage", "footprint_mib", "peak_mib"])
        writer.writeheader()
        writer.writerows(samples)

    stages: dict[str, dict[str, float]] = {}
    for sample in samples:
        entry = stages.setdefault(str(sample["stage"]), {"first_s": float(sample["elapsed_s"]), "samples": 0,
                                                         "max_footprint_mib": 0.0, "peak_at_end_mib": 0.0})
        entry["samples"] += 1
        entry["last_s"] = float(sample["elapsed_s"])
        entry["max_footprint_mib"] = max(entry["max_footprint_mib"], float(sample["footprint_mib"]))
        entry["peak_at_end_mib"] = max(entry["peak_at_end_mib"], float(sample["peak_mib"]))

    # A run that measured nothing, or measured another configuration, is a failure, never a quiet green.
    problems: list[str] = []
    if status != 0:
        problems.append(f"the command exited {status}")
    if not samples:
        problems.append("no footprint sample was taken")
    if "peak_footprint" not in kernel:
        problems.append("`/usr/bin/time -l` printed no peak memory footprint")
    if args.expect_units is not None:
        seen = sorted(set(follower.compute_units))
        if follower.config_defaulted:
            problems.append("config.json was not read: the run used the defaults")
        if seen != [args.expect_units]:
            problems.append(f"the diarizer logged computeUnits {seen or 'never'}, not [{args.expect_units}]")

    summary = {
        "label": args.label, "problems": problems, "compute_units_logged": sorted(set(follower.compute_units)), "command": command, "exit_status": status, "wall_s": round(wall, 1),
        "log_stream": have_log, "samples": len(samples),
        "max_rss_mib": round(kernel["max_rss"] / MIB, 1) if "max_rss" in kernel else None,
        "peak_footprint_mib": round(kernel["peak_footprint"] / MIB, 1) if "peak_footprint" in kernel else None,
        "stages": stages,
    }
    with open(os.path.join(args.out_dir, f"{args.label}.json"), "w") as handle:
        json.dump(summary, handle, indent=2)

    def cell(value: object) -> str:
        return "n/a" if value is None else f"{value:,.0f}" if isinstance(value, float) else str(value)

    lines = [f"### {args.label}", "",
             f"Exit {status}, {wall:.0f} s wall. Whole run (kernel, `/usr/bin/time -l`): "
             f"peak footprint **{cell(summary['peak_footprint_mib'])} MiB**, max RSS {cell(summary['max_rss_mib'])} MiB.",
             "",
             "| Stage | From (s) | Samples | Max footprint sampled (MiB) | Lifetime peak by its end (MiB) |",
             "|---|---:|---:|---:|---:|"]
    for name, entry in sorted(stages.items(), key=lambda item: item[1]["first_s"]):
        lines.append(f"| {name} | {entry['first_s']:.0f} | {entry['samples']:.0f} | "
                     f"{entry['max_footprint_mib']:,.0f} | {entry['peak_at_end_mib']:,.0f} |")
    if not have_log:
        lines += ["", "_The log stream could not start: stages are unknown._"]
    if problems:
        lines += ["", f"**NOT MEASURED ({args.label}): {'; '.join(problems)}.**"]
    table = "\n".join(lines) + "\n\n"
    print(table)
    if args.summary:
        with open(args.summary, "a") as handle:
            handle.write(table)
    return (status or 1) if problems else 0


if __name__ == "__main__":
    sys.exit(main())
