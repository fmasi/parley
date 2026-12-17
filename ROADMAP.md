# Parley — Roadmap

Parley is private, on-device meeting transcription for Apple Silicon — and, increasingly, a
**private context layer that your AI agents can draw on.** Everything is captured on your Mac, on
open models, with nothing phoning home. It's one half of a two-piece stack: **parley** for calls and
meetings, **[mailrag](https://github.com/fmasi/mailrag)** for email. A private, open record of what
was actually said — kept on-device, so you (and your agents) get total recall without renting your
memory to anyone.

**By humans. For agents.**

> This roadmap is directional, not a commitment. Shipped work lives in the
> [releases](https://github.com/fmasi/parley/releases); this is where things are heading. Dates are
> deliberately absent — the sequence is the point. Each stage is a
> [milestone](https://github.com/fmasi/parley/milestones) holding its issues.

---

## Shipped
- **`v0.9.0` · Clean base + provable trust** — a recording never fails silently: a silent mic, a lost
  permission, a gap or a failed write raises an alarm while it lasts; echo detection; a speaker count
  you can correct; secrets in the Keychain
- **`v0.10.0` · Meetings that run themselves** — Parley notices a meeting starting and offers to record
  it (and to stop when it ends); the Core Audio tap captures Continuity, iPhone Mirroring and app calls
- **`v0.11.0`** — a quarter less memory and time per recording; optional mic echo cancellation that
  never touches the recording itself
- **`v0.11.1` · Airgap and echo fixes** — models change only when you ask; recognised words stay off
  the console; echo cancellation that can't silently miss

## Now — `v0.12` · Naming and accuracy
**Done and in testing** (in `main`, shipping in 0.12):

- **Name a recording whenever you like** — while it records, from the menu or the meeting prompt, or
  afterwards in the rename dialog; the files follow. The calendar title fills it in when there is one
- **Open any past recording** to rename its speakers, with better voice samples
- **Re-detect keeps the names you typed** where the voice clearly matches, counts only people, and
  takes seconds instead of minutes
- **Echo that's judged, not guessed** — Parley measures whether the far end actually leaked into your
  mic, tells which side is the copy, and judges echo before small speaker groups are merged away
- **About 300 MB less memory** while detecting speakers
- **A failed transcription says so**, instead of looking like silence

**Still to come in 0.12.** Better words and better speaker attribution, each shipped only when a
benchmark proves it ([evaluation](docs/fluidaudio-evaluation-2026-10.md), [benchmarks](docs/benchmarks/)):

- **A more accurate default speech model** — Parakeet Ultra was measured and is promising, but it
  still invents and drops some speech, so today's model stays the default until it doesn't
- **Names and jargon spelled right** — custom vocabulary from the calendar event. The first design
  (CTC rescoring) measured as a no-go; FluidAudio 0.18.7's decode-time vocabulary for the default
  model, with no extra model to download, is the next candidate
- **Every language out of the box** — Chinese, Japanese and Korean without the manual setup Apple's
  engine needs today, with automatic language routing; Cohere Transcribe 2.0, which detects the
  language itself and now runs in FluidAudio, is the candidate to measure
- **The latest engine fixes** — FluidAudio 0.18.7 repairs words dropped at the seams of long audio
  and separates similar voices better; adopted once our benchmarks confirm it
- **The last echo lines** — the remaining echo on loudspeaker calls, and whether echo cancellation
  should be on by default

## Then — `v0.13` · Speaker memory
- **Name someone once** — Parley recognises them in later meetings, on this Mac only (voice prints
  are biometric data: stored locally, deletable, never shared)
- **A rename dialog built for it** — suggest the people it already knows
- **Speaker identity the compiler checks** — one speaker type instead of matching strings

## Later — `v0.14` · The private context layer
Parley as a context source your agents can query — the part no cloud note-taker can safely offer.

- **A typed transcript** — one schema that every reader and writer shares, the foundation for the rest
- **Agent-queryable meeting history (MCP)** — your agents search and read your own meetings through a
  read-only MCP server on this Mac: off until you turn it on, every read logged, and every transcript
  an agent read says so
- **Meeting threads** — follow a topic across a recurring meeting series
- **Grounded summaries** — decisions and action items that cite the lines they came from
- **Provable provenance** — tamper-evident transcripts; an auditable guarantee that a recording never
  left the machine

## Not yet scheduled
- **Turnkey on-device summaries** — Apple's on-device models, no endpoint to configure
- **Long meetings in any model** — summarise transcripts larger than the model's context
- **Summary templates** per meeting type, and summaries that retry instead of failing

---

## Always true
- **Private by construction** — no account, no upload, no telemetry
- **Open source** (AGPL-3.0) on **open models**
- **Easy to trust and install** — a download from the [releases](https://github.com/fmasi/parley/releases/latest), signed updates in the app; Homebrew distribution planned

*Curious where a specific feature sits? The [issues](https://github.com/fmasi/parley/issues) are
grouped under the milestones above.*
