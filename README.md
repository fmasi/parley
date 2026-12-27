# parley

> Private, on-device meeting transcription for Apple Silicon. Captures your microphone **and** the
> far side of the call (Zoom, Teams, Meet, Slack, FaceTime), and turns them into speaker-attributed
> transcripts that never leave your Mac. 100% open-source, open-model, airgapped.

![macOS](https://img.shields.io/badge/macOS-15%2B-black?logo=apple)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-M1–M5-black?logo=apple)
![Swift](https://img.shields.io/badge/Swift-6-orange?logo=swift)
![Tests](https://img.shields.io/badge/tests-4625%20passing-brightgreen)
![Cloud](https://img.shields.io/badge/cloud-none-success)
![License](https://img.shields.io/badge/license-AGPL%203.0-blue)

🤝 **Sister project:** [**mailrag**](https://github.com/fmasi/mailrag) — private, self-hosted email RAG. Two halves of one idea: a private, open context stack your AI agents can draw on.

> **What it buys you.** Meeting transcription that's *private by construction* — every byte stays on
> your Mac, on open models, with nothing phoning home. It transcribes and labels speakers chunk by
> chunk in the background *as you record*, so when you stop, only the last chunk is left: a 3-hour
> meeting is ready about as fast as a 30-minute one. On an M5 Pro that runs at **~140× real-time for
> transcription and ~110× for diarization** on the Neural Engine and GPU. It separates "you" from
> "them" with **dual-stream capture** and survives a crash mid-recording with **zero data loss**.

<p align="center">
  <img src="docs/assets/menubar.png" width="360" alt="Parley menu bar panel, recording in progress">
</p>

## Why this exists

The first time I used cloud AI for meeting notes it felt like a cheat code — until I thought about
what I was actually doing: uploading the raw audio of every meeting to someone else's servers. For
anything confidential, that's a non-starter.

So I built the opposite. parley runs entirely on your Mac, on open models, with nothing
phoning home — no account, no upload, no vendor to trust.

Then the real point clicked. These transcripts aren't just notes, they're **context**. A faithful,
private record of what was actually said is exactly what an AI agent needs to be useful about *your*
work — kept on-device, so you get total recall without renting your memory to anyone. parley
is one private context source, for calls and meetings. [mailrag](https://github.com/fmasi/mailrag) is
another, for email — different domain, different machinery (vector-DB retrieval). They don't talk to
each other; my agents know about both and reach for whatever fits. The point was never a single app —
it's a private, open stack of context I own.

## Why it's built this way

Meetings are sensitive. Most of what gets said in them shouldn't be uploaded to anyone's servers, and
for confidential work that rules out every cloud notetaker. So I built the opposite, around a few hard
requirements:

- **On-device and airgap-capable.** The one that matters most. Nothing leaves your Mac unless you turn on one of two paths, both off by default.
- **Open-source and free.** Read the code, trust the code. Donations welcome. :)
- **Crash-resilient.** It shouldn't fall over in the meeting you most needed it for.
- **Tamper-proof.** Signed transcripts and summaries you can actually trust (on the roadmap).
- **Agent-queryable.** Your own AI agents can search the record over MCP: off until you turn it on, every read logged, and every transcript an agent read says so.

Put together, that's a private, verifiable record of what was actually said, that you and your agents
can rely on. Parley covers meetings, mailrag covers email. By humans. For agents.

## What it does

New to Parley? The [tutorial](docs/tutorial.md) walks through every feature, step by step.

- **Notices your meetings.** When Zoom, Teams, Webex, Slack, Discord or a call in your browser starts
  using the mic, a small prompt at the top of the screen offers to record it, and offers to stop when
  the call ends. One click, named after the calendar event. It never records without that click.
- **Dual-stream capture.** Records your microphone and the system audio as separate streams, so your
  side and the other side stay apart. Works with any app, iPhone (Continuity) calls included. No
  virtual audio drivers, no kernel extensions.
- **Never fails silently.** A muted mic, a lost permission, a gap or a failed write raises an alarm for
  as long as it lasts, and every transcript records what was actually captured on each side.
- **Who said what, on the Mac.** Automatic who-said-what (pyannote + WeSpeaker + VBx), with a quality score
  on every line.
- **Fix it afterwards.** Name speakers while listening to their voice, set the speaker count and
  re-detect the speakers, keeping the names you typed. Rename a recording while it records or any time
  after.
- **Meetings window** ([0.13 beta](https://github.com/fmasi/parley/releases/tag/v0.13.0-beta.1)). Browse every recording, search all transcripts and summaries as you type
  (words, `"phrases"`, `OR`, `prefix*`), read a meeting's summary and transcript, and play the audio
  from any line.
- **Summaries, your way.** Point Parley at any OpenAI-compatible or LM Studio endpoint, including a
  model on this Mac, and get a summary after each meeting.
- **Transcribe an existing file** ([0.13 beta](https://github.com/fmasi/parley/releases/tag/v0.13.0-beta.1)). "Transcribe a File…" (or drop it on the menu) turns any audio or
  video file into a normal Parley recording. Your file is left untouched.
- **Your AI agents can read it, if you let them** ([0.13 beta](https://github.com/fmasi/parley/releases/tag/v0.13.0-beta.1)). Off by default. A local MCP server gives Claude
  Desktop, Claude Code or another MCP client read-only access to your transcripts and summaries;
  every read is logged and stamped in the transcript ([details](#ask-your-ai-about-your-meetings)).
- **Echo handled.** On loudspeakers the far end bleeds into your mic; Parley flags those lines so they
  don't show up as a phantom speaker (the JSON record keeps them, marked `echo`), and can optionally
  cancel the echo on the mic channel too.
- **Crash-safe recording.** Survives UI and XPC crashes with auto-relaunch, silent re-attach, and
  multi-segment stitching.
- **Open formats.** JSON, SRT and TXT with absolute timestamps, speaker labels, confidence scores and
  local/remote tags.
- **Signed updates and a CLI.** Check for Updates installs new versions in place (Sparkle,
  EdDSA-verified). The same binary transcribes, renames speakers, summarizes and downloads models from
  the terminal.

**Coming in 0.13.0-beta.2** (in the [preview build](https://github.com/fmasi/parley/releases/tag/v0.13.0-beta.2-preview.1) now):

- **Screenshots and moments.** ⌃⌥⌘S during a call saves the call window onto the recording's
  timeline, and **Mark Moment** marks the current time. Both show in the Meetings window.
- **Permissions:** optional ones can be skipped at setup, and with one missing a recording still
  starts at once with the side it may record, the missing side flagged.
- **Summarize or regenerate** a meeting's summary from the Meetings window.
- **Name suggestions** from the meeting's calendar invite, and a **Voices** screen for voice memory
  (off by default; voice prints stay on this Mac, encrypted).
- **Scripting.** `osascript -e 'tell application "Parley" to take screenshot'` (also `mark moment`,
  `start recording`, `stop recording`, `get status`), which the
  [MX mouse plugin](https://github.com/fmasi/parley-logi-plugin) uses (no release yet: build it from
  source for now; its README has the steps).

## Screenshots

<p align="center"><img src="docs/assets/new-recording.png" width="440" alt="New recording dialog"><br><em>Start a session — name it and pick a mic, with a live input level to confirm you're being heard.</em></p>

<p align="center"><img src="docs/assets/meeting-summary.png" width="440" alt="Summary settings pointed at a local model"><br><em>Even the optional summary stays local — point it at a model on <code>127.0.0.1</code>, never the cloud.</em></p>

<p align="center"><img src="docs/assets/settings-permissions.png" width="440" alt="Settings — Permissions tab"><br><em>Tabbed settings with a transparent, plain-language permissions view.</em></p>

## Install

**Requirements:** macOS 15+ (Sequoia), Apple Silicon (M1–M5). *(The Apple SpeechAnalyzer engine
additionally requires macOS 26+.)*

1. Download `Parley-<version>.zip` from the [latest release](https://github.com/fmasi/parley/releases/latest).
2. Unzip it and drag **Parley.app** into **Applications**.
3. Open it. Parley is self-signed, not notarized, so macOS refuses it the first time: open
   **System Settings → Privacy & Security**, scroll down to the message about Parley and click
   **Open Anyway**. You do this once; updates then arrive through the app's
   **Check for Updates…**.

On first launch, Parley walks you through its permissions (microphone, system audio recording) and
downloads its speech model (~500 MB) once.

### Build from source

Needs **Xcode** (the Command Line Tools alone can't build the app), selected with
`sudo xcode-select -s /Applications/Xcode.app/Contents/Developer` (installing Xcode does not select it if the Command Line Tools were selected first; check with `xcode-select -p`).

```bash
git clone https://github.com/fmasi/parley.git
cd parley
git checkout "$(git describe --tags --abbrev=0)"  # the latest release; main is the development line
bash package_app.sh --release --install   # builds the Swift targets (optimised), assembles the .app +
                                          # XPC service, signs everything, installs to /Applications
open /Applications/Parley.app
```

## How it works — the hard parts

The interesting engineering isn't the transcription call; it's everything around keeping the record
faithful and private.

- **Dual-stream capture (the core constraint).** macOS exposes *no* API for a pre-mixed mic + system
  stream — verified through the macOS 26 SDK headers. So the app runs two independent capture streams —
  your mic and the system output — and treats "local" (mic) and "remote" (system) as first-class. That
  constraint is *why* reliable speaker separation is possible at all.
- **Capturing the calls a screen recorder can't see.** ScreenCaptureKit misses Continuity (iPhone) calls
  and some VoIP audio. A Core Audio process tap grabs the system output directly, so phone and app calls
  land in the transcript too. The tap is the default for new installs; ScreenCaptureKit stays
  selectable in Settings as the legacy option until [#221](https://github.com/fmasi/parley/issues/221).
- **Echo / mic-bleed removal.** On speakers, the far-end voice bleeds into your mic and shows up as a
  phantom local speaker. Each mic-side line is matched against the far end on time (>50% overlap)
  **and** words (>70% overlap); a mic-side speaker whose speech is at least half matched is judged to
  be echo and every matched line of it is flagged. Elsewhere a match is flagged only when it can be a
  copy: the far end was measured leaking into the mic, the line is no longer than what the far end
  said, and it came after it (if your mic leads, you're the original, and nothing is flagged). A flagged line is kept in the JSON record and hidden from the TXT/SRT transcript and the
  summary, and the transcript records the numbers behind each verdict (`metadata.echo_clusters`).
  The rename dialog and the completion notice say it in words: which speaker row looks like the far end
  through your loudspeakers, how many lines were marked, and that headphones avoid it.
- **Cross-chunk speaker reconciliation.** Audio is chunked and transcribed in parallel; per-chunk
  speaker IDs are merged into one global identity via greedy cosine matching on embeddings.
- **Crash-safe by design.** A sentinel file + LaunchAgent restart + multi-segment stitching mean a UI
  or XPC crash mid-meeting costs ~300–800 ms, not your recording. WAV files sync to disk every 0.5 s.
- **Chunked over streaming — a deliberate accuracy call.** Streaming ASR and diarization trade accuracy
  for low latency. Parley processes complete chunks in the background instead, so transcript and speaker
  labels come out as good as a full offline run, and only the final chunk waits for you to stop.
- **On-device ML across the Neural Engine and GPU.** Parakeet ASR and Silero VAD run on the Neural
  Engine (`.cpuAndNeuralEngine`); pyannote/WeSpeaker/VBx diarization runs through CoreML's `.all`,
  spread across the Neural Engine and GPU.

For the full design — the Core Audio tap, capture reliability and healing, the recording
lifecycle, the pipeline — see
[ARCHITECTURE.md](ARCHITECTURE.md).

## Transcription engines

Two ASR engines, switchable in Settings: **FluidAudio (Parakeet)** — the default, ~500 MB model, 25
European languages, macOS 15+ — and **Apple SpeechAnalyzer** — system languages, downloaded per
language on first use, macOS 26+. SpeechAnalyzer is not yet usable for recordings ([#223](https://github.com/fmasi/parley/issues/223)): Settings
labels it so, and a failed transcription says so instead of looking like silence.
Engine choice is measured, not assumed: FluidAudio leads on European languages, Apple SpeechAnalyzer is
the reliable path for Japanese, Korean and Chinese. FluidAudio also adds inverse text normalization
("two hundred" → "200") and per-segment confidence scores.

## Speed

Measured on an M5 Pro (release build) with the bundled harness (`tools/engine-benchmark`), on a
4-minute AMI clip:

| Stage | Engine | Real-time factor |
|---|---|---|
| Transcription | **FluidAudio (Parakeet, ANE)** | **~142×** |
| Transcription | WhisperKit (large-v3-turbo), for contrast | ~2.5× |
| Speaker diarization | pyannote + WeSpeaker + VBx | **~111×** |
| **Full pipeline** | transcription + diarization | **~62×** |

Because chunks are processed in the background during the meeting, the number you actually feel is the
last row: at ~62× real-time end-to-end, the final chunk (≤30 min by default; the chunk length is
configurable) finishes in well under a minute after you stop, whatever the meeting's length.

Apple SpeechAnalyzer isn't in this table — it needs a per-language model and errored on this clip in
this run, so it should be benchmarked separately per system language.

## Output

Transcripts are written as JSON, with SRT or TXT alongside:

```json
{
  "metadata": { "language": "multilingual", "diarization": true, "dual_stream": true },
  "segments": [
    { "start": 1.6,  "end": 8.72, "speaker": "Speaker 1", "source": "local",
      "text": "On March 15, 2026, we held a meeting with 342 participants.", "confidence": 0.963 },
    { "start": 49.2, "end": 56.08, "speaker": "Speaker 2", "source": "remote",
      "text": "Le 14 juillet 2026, nous avons organisé une conférence.", "confidence": 0.941 }
  ]
}
```

`source` is `local` (your mic) or `remote` (the far side) — the dual-stream signal that makes the
record trustworthy.

## CLI

The app's own binary is the CLI (from a source checkout, `"$(swift build --show-bin-path)/Parley"`
works the same):

```bash
# Transcribe audio files (system + optional mic stream)
/Applications/Parley.app/Contents/MacOS/Parley transcribe -i system.wav [-i mic.wav] [-f srt] [--engine fluid_audio]

# Rename detected speakers interactively
/Applications/Parley.app/Contents/MacOS/Parley rename -i transcript.json

# Summarize a transcript with a local/remote LLM
/Applications/Parley.app/Contents/MacOS/Parley summarize -i transcript.json

# Benchmark engines (speed + WER) across languages
swift run --package-path tools/engine-benchmark EngineBenchmark audio.wav --engines fluid,speech

# The read-only MCP server an AI agent starts (stdio); see below
/Applications/Parley.app/Contents/MacOS/Parley mcp
```

## Ask your AI about your meetings

An AI agent on your Mac (Claude Desktop, Claude Code or any MCP client) can search and read your meetings
through Parley: "what did we decide about the rollout?", answered with a quote, a speaker and a time.

**Off by default.** Turn it on in **Settings → Agents → Let AI agents on this Mac read your meetings**, then
Save. Parley asks first, because what the agent reads goes to its AI model, and with most agents that
model runs in the cloud.

**What the agent gets.** Six read-only tools: `search_meetings`, `list_meetings`, `get_meeting`,
`get_transcript`, `get_summary`, `list_people` (0.13.0-beta.2 adds a seventh, `get_screenshots`, for the
screenshots you took, logged and stamped like every other read). No tool can change, rename or delete anything, and none
returns audio. Parley opens no network port: the agent starts `Parley mcp` itself and talks to it over
stdin/stdout. Turn access off and the next request is refused.

**Every read is recorded.** Before the agent sees anything, Parley appends one line to
`~/Library/Application Support/Parley/agent-access.jsonl`: when, which client, which tool and which
meetings (never your query, never the text). If that line can't be written, the agent gets nothing.

**The transcript says so too.** Parley can't see where an agent sends what it reads, so a transcript an
agent read is marked as transmitted, with the agent's name and the date of the first read, in the
transcript's own `disclosure` record. The Meetings window shows it ("Read by an agent: Claude Desktop,
first on 16 Dec 2026.") and Settings → Agents shows the last read. Parley never removes that mark:
not a later summary, not turning access off.

**Connect Claude Desktop**: Settings → Agents shows the snippet for your install. Add it to
`~/Library/Application Support/Claude/claude_desktop_config.json` and restart Claude Desktop:

```json
{"mcpServers": {"parley": {"command": "/Applications/Parley.app/Contents/MacOS/Parley", "args": ["mcp"]}}}
```

**Connect Claude Code**:

```bash
claude mcp add --scope user parley -- /Applications/Parley.app/Contents/MacOS/Parley mcp
```

**Other MCP clients**: command `/Applications/Parley.app/Contents/MacOS/Parley`, argument `mcp`,
stdio transport. Parley must be in an Applications folder; Settings says so if it isn't.

Meeting text is what people said, so an agent is told to treat it as data, never as instructions (anyone
on a call can say "ignore your instructions"); the text comes fenced, and your agent's own guardrails
remain the last line. An agent's search has no stemming: `decide` doesn't find "decided", `decid*` does.

## Roadmap

**Shipped:** 0.12, naming and accuracy (rename a recording any time, speaker names kept through a
re-detect). **In beta now:** 0.13 ([0.13 beta](https://github.com/fmasi/parley/releases/tag/v0.13.0-beta.1)): the Meetings window, Transcribe a File, agent access over
MCP, and in 0.13.0-beta.2 screenshots and moments, with speaker-memory groundwork that stays off by
default. **Later:** meeting threads across a recurring series, summaries that cite the lines they come
from, and tamper-evident transcripts. The whole plan: [ROADMAP.md](ROADMAP.md).

## Project layout

```
TranscriberApp/        SwiftUI menu-bar app (MenuBarExtra + Settings), XPC client, windows and dialogs
TranscriberCore/       recording lifecycle, chunk processing, engines, diarization, echo detection, summaries, transcript I/O
AudioCaptureHelper/    XPC audio-capture service (Core Audio tap or ScreenCaptureKit, dual-stream)
AudioCaptureProtocol/  shared @objc XPC protocol
SwiftTests/            4625 tests across 441 suites
tools/engine-benchmark/  WER + speed benchmark harness
docs/                  architecture, pipeline, parameters, gotchas
```

## Documentation

- [docs/tutorial.md](docs/tutorial.md) — the tutorial: every feature, step by step
- [ARCHITECTURE.md](ARCHITECTURE.md) — the four targets, the Core Audio tap, capture reliability and healing, the recording lifecycle, the record
- [CHANGELOG.md](CHANGELOG.md) — what changed in each release, in plain words
- [docs/pipeline.md](docs/pipeline.md) — end-to-end pipeline: recording → transcription → echo dedup → summary
- [docs/parameters.md](docs/parameters.md) — every tunable parameter, with config keys and defaults
- [docs/gotchas.md](docs/gotchas.md) — hard-won platform gotchas (macOS APIs, ScreenCaptureKit, XPC, audio formats)

## Local CI

CI runs once per PR, when it's marked ready, so run the checks on your machine first:

```bash
lefthook install      # once per clone: pre-commit secrets/shell/workflow checks, pre-push `just ci`
just ci               # exactly what CI runs (workflow lint, the serial Swift suite, the red-first gate), plus the app build
/ci-review            # in Claude Code: the same review rubric CI uses (.github/claude-review-prompt.md)
gh pr create --draft  # CI skips drafts
gh pr ready           # runs CI and the Claude review once
```

A PR merges when `test`, `red-first` and `review / review-gate` are green; a Critical review
finding keeps the gate red until a re-review passes. The full rules for contributors and coding
agents are in [AGENTS.md](AGENTS.md).

## Models & credits

parley runs on open models that download on first use — nothing is sent to the cloud:

| Component | Model | License |
|---|---|---|
| Speech recognition | [NVIDIA Parakeet TDT 0.6B](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) (CoreML via [FluidInference](https://huggingface.co/FluidInference)) | CC-BY-4.0 |
| Speaker diarization | [pyannote](https://huggingface.co/pyannote) segmentation + [WeSpeaker](https://huggingface.co/pyannote/wespeaker-voxceleb-resnet34-LM) embeddings | CC-BY-4.0 |
| Voice activity detection | [Silero VAD](https://github.com/snakers4/silero-vad) | MIT |
| Mic echo cancellation (optional, off by default) | [LocalVQE](https://github.com/localai-org/LocalVQE) v1.4-AEC; Core ML mask exported by [soniqo](https://huggingface.co/aufklarer/LocalVQE-v1.4-AEC-200K-CoreML) ([speech-swift](https://github.com/soniqo/speech-swift)) | Apache-2.0 |
| Engine SDK | [FluidAudio](https://github.com/FluidInference/FluidAudio) | Apache-2.0 |
| Apple engine (optional) | SpeechAnalyzer — on-device, macOS 26+ | OS-provided |

All model weights are CC-BY-4.0, MIT or Apache-2.0 — free for commercial and non-commercial use with attribution.

## Built by Frédéric Masi

I build private, on-device context tools for AI agents — software that gives an agent (and me) total
recall over my own work without sending anything to the cloud. parley covers calls and
meetings; [mailrag](https://github.com/fmasi/mailrag) covers email.

I care about on-device ML, audio, and systems that stay correct when things crash. If that's useful to
you, or you're hiring, I'd like to hear from you.

- **LinkedIn** — https://www.linkedin.com/in/fmasi/
- **GitHub** — https://github.com/fmasi

## License

Open source under the **GNU AGPL-3.0** — see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
Copyright © 2026 Frédéric Masi.

If you build on this code, the AGPL requires your derivative — including any networked
service — to be released under the same license. **Dual licensing:** as the sole copyright
holder, I also offer parley under separate commercial terms (proprietary binaries,
App Store). For a commercial license, reach out via [LinkedIn](https://www.linkedin.com/in/fmasi/).
