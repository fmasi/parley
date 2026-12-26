# Memory fit: the whole pipeline on a small Mac

Does a meeting's processing fit on the 8 GB MacBook Air M1 that Parley targets? The **Memory fit**
workflow (`.github/workflows/memory-fit.yml`) answers it on GitHub's `macos-15` runner: an M1 with
7 GB of RAM, free on this public repo. It runs the whole offline pipeline (Parakeet ASR, FluidAudio
diarization and Silero VAD) headless on the public AMI fixture `ES2004a.Mix-Headset.wav` (about 17 min,
four speakers), once with `diarization_compute_units: all` (the default, the GPU) and once with
`neural_engine`, and writes the peak memory of each run, per stage, into the job summary.

It is manual only: it never runs on a pull request or a push, and it is not a required check.

```bash
gh workflow run memory-fit.yml --ref <branch>     # or Actions → Memory fit → Run workflow
gh run watch                                      # then open the run's summary
```

Run it for a change that moves memory (a model, a decode, a buffer as long as a recording) and paste
the tables into the PR ([development-process.md](../development-process.md) §4).

## What it measures

`scripts/memory-fit.sh` makes a throwaway home (`scripts/test-home.sh`, as the test suite does), fetches
the models with `Parley download-models --asr` (the diarization and VAD models plus the ~500 MB speech
model), writes a minimal `config.json` per run and calls `scripts/memory-fit.py` around
`Parley transcribe -i ES2004a.Mix-Headset.wav`. The binary is the release bundle `dev.py --build`
makes in `dist/` (never installed; ad-hoc signed and not hardened, so `footprint` can read it).

For each run, `memory-fit.py` reports:

- **Peak footprint** and **max RSS** of the whole run, from the kernel (`/usr/bin/time -l`). Footprint
  (`phys_footprint`) is the number Activity Monitor's Memory column and the kernel's memory limits use;
  it is the one to compare.
- **Per stage**, the largest footprint sampled (every second, `footprint -p`) and the kernel's lifetime
  peak by the end of the stage. Stages come from log lines the pipeline already writes, followed with
  `log stream`: `startup`, `asr-load`, `asr`, `diarize+vad` (they run concurrently on a stream, so they
  are one stage), `assemble`, `done`. A stage whose marker did not appear is `unknown`, never guessed.

The CSV of samples and a JSON summary per run go to `$RUNNER_TEMP/memory-fit` (not uploaded).

## Reading the numbers

- The runner is a virtual machine. Core ML has no Neural Engine there, so `neural_engine` falls back to
  the CPU or GPU: the two runs compare what each request costs the diarizer in memory on that machine,
  not ANE speed. On a real Mac the ASR encoder's weights live in the ANE's own process and are not in
  Parley's footprint (benchmarks/2026-11-24-asr-v3-int8v2-ultra.md); on the VM they may be.
- One process transcribes one 17-minute file: the CLI path (`TranscriptionRunner.run`), not the app's
  chunked recording path, whose chunks are 30 minutes at most. A 17-minute file is a lower bound for a
  full chunk.
- The sources need the macOS 26 SDK (#297). The workflow selects the newest `Xcode_26*.app` on the
  `macos-15` image and fails naming what is there if none is.

## A reference run (local only, not the runner)

On an M5 Pro (macOS 27.3, release build of this branch, 2026-12-26), `ES2004a` end to end:

| `diarization_compute_units` | Peak footprint | Max RSS | Wall | Peak by stage (asr → diarize+vad) |
|---|---:|---:|---:|---|
| `all` (default, GPU) | 786 MiB | 517 MiB | 41 s | 197 → 786 MiB |
| `neural_engine` | 246 MiB | 366 MiB | 23 s | 172 → 246 MiB |

The diarizer on the GPU is what sets the peak (about 0.6 GB on top of the ASR); on the Neural Engine its
weights and buffers live outside Parley's footprint. Compare runner numbers only with runner numbers: no
runner number exists yet. A dispatched workflow must be on the default branch, so the first runner measurement comes
after this lands.

## Running it locally

```bash
python3 scripts/dev.py --build                    # release bundle in dist/, nothing installed
bash scripts/memory-fit.sh dist/Parley.app/Contents/MacOS/Parley /tmp/memory-fit
```

Never on a real recording: the script only takes the AMI fixture. Each local run works in a fresh throwaway home whose
model cache is a copy of yours: when your own cache has no speech model, every run downloads it again (~500 MB) into
that copy and drops it with the home. Open Parley's Setup once, or run `Parley download-models --asr` outside the
script, to keep it.

A run that measured nothing (no sample, no kernel peak), or measured another configuration (the config was not read,
or the diarizer logged other `computeUnits` than the run's), fails with a `NOT MEASURED` line instead of a table that
looks fine.
