# Profiling and measuring Parley

How to measure Parley's memory, CPU, heat and concurrency, and what to record. The target Mac is the base
**MacBook Air M1 with 8 GB**: Parley is meant to stay on all day without anyone noticing it.

Rules for every recipe here:

- **Never on real recordings.** Use the public AMI fixture (`fixtures/diarization/ES2004a.Mix-Headset.wav`, fetched by
  `just test`) or synthetic speech made with `say`. A real call is measured only by the owner, on the owner's Mac, and
  only aggregates leave it.
- **Release builds for numbers.** `python3 scripts/dev.py` builds and installs a release build. A debug build
  (`--debug-build`) is several times slower and allocates differently (gotcha 84); never quote its timings.
- **Write the build down:** `defaults read /Applications/Parley.app/Contents/Info.plist ATGitDescription`.
- Nothing here needs a network connection, and nothing sends anything anywhere.

## 1. Footprint over time: `scripts/footprint-sampler.py`

Samples `phys_footprint` (the number Activity Monitor's Memory column and the kernel's memory limits use) of Parley and
its capture helper every few seconds to a CSV, with the kernel's own lifetime peak. Standard library only.

```bash
python3 scripts/footprint-sampler.py                          # every 5 s until Ctrl-C
python3 scripts/footprint-sampler.py -i 2 -d 3600 --thermal -o ~/Desktop/m1-air-call.csv
python3 scripts/footprint-sampler.py --vmmap                  # plus `vmmap --summary` at the start and the end
```

The summary printed at the end gives, per process: the idle footprint (median of the lowest tenth of the samples), the
peak seen in the samples, the lifetime peak (`phys_footprint_peak`, which catches a spike between two samples), and the
median. The helper exits when Parley is idle, so its columns are empty then (not zero). `--thermal` adds `pmset`'s
thermal warning level and power mode (`powermode` 1 = Low Power) per sample; the app itself logs every change of
`ProcessInfo.thermalState` and Low Power Mode it sees (`log stream --predicate 'subsystem == "eu.fmasi.parley"' | grep
"Processing conditions"`).

`footprint` and `vmmap` read a process of your own user without root. A build signed with the hardened runtime (a
notarized release) refuses them; the builds `dev.py` installs are not hardened.

## 2. Signposts: where the time goes

Parley marks its expensive stages with `os_signpost` intervals: subsystem `eu.fmasi.parley`, category `performance`
(`PerformanceSignposts`). Each costs about one log line, a handful per chunk; nothing is emitted per audio buffer, and
the capture helper emits none. They carry only a stage name and a count (a chunk index, a speaker count), never a name,
a path or any text of a meeting.

| Interval | Where |
|---|---|
| `chunk` | one recording chunk, end to end (`ChunkProcessor`); count = chunk index |
| `transcribe`, `diarize`, `vad` | per stream within a chunk |
| `echo-cancel`, `far-end-lift` | the mic's echo cancellation (when on) and the lift measure |
| `archive` | the chunk's AAC archive; count = chunk index |
| `finalize` | the recording's transcript merged from its chunks; count = chunks |
| `redetect-decode`, `redetect-prepare`, `redetect-cluster`, `redetect-diarize` | the rename dialog's Re-detect |
| `library-pass` | one library index reconcile |
| `summary` | the auto-summary (the model's time is in its own process) |

See them live: `log stream --signpost --predicate 'subsystem == "eu.fmasi.parley" AND category == "performance"'`. In
Instruments, add the **os_signpost** instrument (or use the template below) and filter on the subsystem.

## 3. Instruments from the command line (`xctrace`)

`xcrun xctrace list templates` lists what this Xcode has. Attach to the running app (`--attach Parley`) or launch it
(`--launch -- /Applications/Parley.app/Contents/MacOS/Parley`) to see the launch too. A trace opens in Instruments.

```bash
# CPU: where a chunk's processing spends its time. Start, then Stop a short `say` recording in Parley.
xcrun xctrace record --template 'Time Profiler' --attach Parley --time-limit 180s --output ~/Desktop/parley-cpu.trace

# Memory: allocations by call stack, and what stays alive after a recording (Mark Generation before/after).
xcrun xctrace record --template 'Allocations' --launch -- /Applications/Parley.app/Contents/MacOS/Parley \
  --time-limit 600s --output ~/Desktop/parley-alloc.trace

# Leaks: run a recording and a re-detect, then let it sit idle for a minute.
xcrun xctrace record --template 'Leaks' --attach Parley --time-limit 300s --output ~/Desktop/parley-leaks.trace

# Stages on a timeline, next to CPU: signposts + Time Profiler in one trace.
xcrun xctrace record --template 'Time Profiler' --instrument 'os_signpost' --attach Parley \
  --time-limit 300s --output ~/Desktop/parley-stages.trace

# Heat: the Thermal State instrument beside the stages, for a long recording's processing on the Air.
xcrun xctrace record --template 'Time Profiler' --instrument 'os_signpost' --instrument 'Thermal State' --attach Parley \
  --time-limit 1800s --output ~/Desktop/parley-thermal.trace

# Core ML and the Neural Engine: which model runs where, and for how long.
xcrun xctrace record --template 'Core ML' --attach Parley --time-limit 300s --output ~/Desktop/parley-coreml.trace
```

`Allocations` sees only what is allocated after it attaches: launch the app under it to see a recording from its
first chunk. The Neural Engine's own memory is not in Parley's footprint (the ASR encoder's ~430 MB lives in the ANE's
process); the Core ML trace shows it.

`xctrace export --input ~/Desktop/parley-stages.trace --toc` lists a trace's tables;
`xctrace export --input … --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost-interval"]'` exports the
intervals as XML, for numbers to paste into a PR.

## 4. Memory pressure

`memory_pressure` makes the kernel send the warning and critical notifications Parley listens for (`ModelResidency`
releases the speech models, `SpeakerAnalysisCache` drops a kept analysis). Two ways:

```bash
sudo memory_pressure -S -l warn       # simulated: the notification only, no real pressure (root); Ctrl-C to end
sudo memory_pressure -S -l critical
memory_pressure -l warn               # real: allocates until the warning fires, and holds it (pages out on 8 GB)
```

Run it against a build from `dev.py`, during a recording's processing and during a Re-detect, with the sampler (§1)
running. What to check: the footprint falls within seconds of the warning, the recording still finishes with every chunk
(`chunks` in the transcript match the recording's length), and nothing is logged as failed. A Re-detect under critical
pressure may be slower (the analysis is rebuilt); it must not fail.

## 5. Sanitizers on the test suite

Thread Sanitizer (data races) and Address Sanitizer (memory errors) on the Swift tests. Use a scratch path of its own,
so the normal build is not thrown away, and run a few suites, not the whole suite at once (TSan slows tests 5–15×):

```bash
bash scripts/swift-test.sh 'ChunkProcessorTests|LibraryIndexCoordinatorTests|FolderReadsTests' \
  --sanitize thread --scratch-path .build-tsan
ASAN_OPTIONS=detect_leaks=0 bash scripts/swift-test.sh 'WavFileWriterTests|AudioBlockIOTests' \
  --sanitize address --scratch-path .build-asan
```

`TSAN_OPTIONS=halt_on_error=0` keeps going after a first report. Expected under ASan:
`IOCycleStatsTests.recordingACycleAllocatesNothing` fails, because ASan replaces `malloc` and the test's allocation
counter (libmalloc's `malloc_logger` hook) then sees nothing; it says so in its own message. That is the instrument, not
a finding.

Last runs (2026-12-19, M5 Pro, Xcode 27). Address Sanitizer, main `c94f3a9`: no report in 297 tests of 17 audio,
I/O, index and MCP suites. Thread Sanitizer: no report in 223 tests of 22 concurrency suites at `c94f3a9`; on this
branch, 911 tests of 109 suites (the thermal throttle, the chunk processor, the library coordinator, every
`RecordingCoordinator*` suite, the re-detect, the MCP server, the voice-print store) passed with 5 reports, all in
TEST code: a fake folder read that sets a plain captured flag on a `FolderReads` queue while `Harness.until` polls it
from the test (`RecordingCoordinatorImportTests.aRecordingFolderThatDoesNotAnswerIsRefused`,
`RecordingCoordinatorFolderReadsRoundETests.aStartDuringASlowRetryReadOfItsFolderWaitsForItsAnswer`,
`TranscriptionRunnerReadsRoundETests.slowLeftoverDeletesNeverMakeTheFolderNotAnswering`,
`RecordingCoordinatorYieldAndFolderTests.aStartDuringTheSalvageReadIsLeftUntouched`). The product code they drive
reported nothing; the flags want a lock or an atomic. Findings, when there are any, go to a GitHub issue each, not into an unrelated PR.

## 6. Measuring on an 8 GB MacBook Air M1

What to run, and the numbers to write down (in the PR or a dated report under `docs/benchmarks/`), with the build
(`ATGitDescription`), macOS, and whether it was on battery.

1. **Idle.** Quit and relaunch Parley; wait 2 minutes; `python3 scripts/footprint-sampler.py -i 5 -d 300`. Record the
   idle footprint and the lifetime peak since launch. Activity Monitor's Energy tab: Parley's "Avg Energy Impact" and
   idle wake-ups over the 5 minutes.
2. **A 30-minute recording's processing.** Play `say`-generated speech (or the AMI file) through the speakers into a
   recording for 30 minutes, with the sampler running (`-i 2 --thermal`). Record: the footprint during the call, the
   peak at the rotation and at Stop, how long from Stop to "Transcription complete", the thermal level reached, and
   whether the machine swapped (`sysctl vm.swapusage` before and after).
3. **Re-detect.** On that recording, Re-detect the mic channel at 2 with the sampler running. Record the peak and the
   time. Repeat with Low Power Mode on.
4. **Thermal.** With Low Power Mode on, record and stop two short recordings back to back: the menu says "Low Power
   Mode: transcribing one part of the recording at a time" while the second waits, and both transcripts are complete.
   The heat path (serious, critical) cannot be forced by a user: note any `Processing conditions: thermal serious` line
   the log shows during step 2, and what the menu said meanwhile.
5. **Memory pressure.** Step 3 again while `memory_pressure -l warn` runs (real pressure; note the swap before and after).

### Neural Engine or GPU for diarization (`diarization_compute_units`)

The diarizer runs on the GPU by default (`all`); the Neural Engine (`neural_engine`) measured about half its memory at
nearly the same time on an M5 Pro (docs/parameters.md). The M1's Neural Engine is older, so measure on the Air:

```bash
# For each value: set it in ~/Library/Application Support/Parley/config.json, then (Parley quit):
#   "diarization_compute_units": "all"        then        "neural_engine"
/usr/bin/time -l /Applications/Parley.app/Contents/MacOS/Parley transcribe \
  -i fixtures/diarization/ES2004a.Mix-Headset.wav --no-split --output-dir /tmp/parley-cu-test 2>&1 \
  | grep -E "real|peak memory footprint|maximum resident"
```

Run each value three times (the first run compiles the models for the device; drop it). Record the median wall time and
peak memory footprint for each, and compare the transcripts' speakers (`jq '.segments[].speaker' … | sort | uniq -c`):
the speakers should agree. Put `diarization_compute_units` back as it was afterwards.

## 7. Proposal: a memory-fit smoke on CI (not added)

A `workflow_dispatch`-only job on a `macos-15` runner (the repo is public: its minutes are free) could run the CLI on the
AMI fixture under `/usr/bin/time -l` and fail when the peak footprint passes a budget (for example 1.5 GB for a
17-minute file), so a change that doubles memory is caught before a beta. Not added: GitHub's runners are not an M1
Air (other chips, 7–14 GB, a shared host), the models (~500 MB) would be fetched on every run unless cached, and the
budget needs a few measured runs to set. If it is added, it follows the CI rules (`ci-guidelines`): manual trigger only,
never on push or pull request, a timeout, a concurrency group, SHA-pinned actions, actionlint and zizmor clean.

## 8. Thermal and Low Power Mode: what Parley does

The rules are in docs/pipeline.md, "Thermal and Low Power Mode" (`ProcessingPolicy`). In short: hot or in Low Power
Mode, a recording's chunks are transcribed one at a time (per recording) and Parley's own work drops to utility; hot,
the Meetings index still reads the day folders it is told about, and only its full check of the folder waits, 10
minutes at most (the window and agents are told). Capture is never touched and nothing is skipped.
