# Changelog

What changed in each Parley release, in plain words, newest first. Each version links to its full
release notes. Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Numbers in
brackets are GitHub issues or pull requests. Versions before 0.8 were written up less fully, so
their entries are shorter.

Parley records and transcribes on your Mac. It sends nothing anywhere unless you set up a summary
endpoint, or turn on agent access, yourself.

## [Unreleased]

Nothing yet.

## [0.13.0-beta.2] - 2026-12-31 (beta)

Released with limited testing on real Macs: first-time setup on a new Mac has not been tried on this build.

### Added
- **Meeting screenshots.** ⌃⌥⌘S or the menu saves the call window at its place in the recording, and
  Mark Moment marks a time. Both show in the Meetings window. Scripts and a Logitech plugin can do the
  same through Apple Events. (#209, #416)
- **Agents find screenshots and marked moments on their own**, and can look at the images when agent
  access is on. Every read is logged. (#416)
- **Names from the calendar invite** in the rename dialog, never filled in by themselves. (#408, #415)
- **Voices (off by default).** Parley can suggest people you have named before. Voice prints are
  encrypted and stay on this Mac. (#68, #413)
- **Summarize** and **Regenerate Summary…** in the Meetings window. (#403)
- When re-detect is unsure whether two voices are one person, it asks. (#410)

### Changed
- **No surprise permission prompts.** A recording starts at once with the sides you allowed, and an
  alarm says what is missing. (#419)
- Much less memory: about 40 MB at rest on a test run, down from about 450, and about 0.5 GB instead of
  4 GB to re-detect a 2-hour recording. (#400, #401)
- On a hot Mac or in Low Power Mode, recordings are transcribed one part at a time. (#404)
- Re-detect reaches the number of speakers you state when the voices are clearly different. (#407, #409)
- Speech engine (FluidAudio 0.18.8) and updater (Sparkle 2.11.0) updated. (#418, #402)

### Fixed
- A USB headset's or speakerphone's microphone can no longer be recorded as the other side, and false
  drift and padding warnings after a pause are gone. (#405)
- Saving Settings no longer undoes a choice made elsewhere since Settings was opened. (#413)
- Re-detect never runs beside a recording, and scratch audio left by a crash is removed. (#399)
- Parley warns when the recordings folder is in a synced folder such as iCloud Drive. (#399)

## [0.13.0-beta.1] - 2026-12-19 (beta)

### Added
- **Meetings window.** Browse every past recording, search all transcripts and summaries as you
  type, read the transcript and summary, play audio from any line, rename, show in Finder. It only
  reads: it never changes a recording. (#152)
- **Transcribe a File…** Turn any audio or video file (a Zoom or QuickTime export, a voice memo)
  into a Parley transcript with speakers, rename dialog and summary. Every audio track is used;
  files up to 3 hours.
- **Agent access (off by default).** Settings → Agents lets an AI agent on this Mac, such as
  Claude Desktop or Claude Code, search and read transcripts and summaries, read-only and text only.
  Every read is logged and stamped into the meeting's record.
- **Never ask for this app** in the meeting prompt, with a list in Settings → General. (#385)

### Changed
- Speech engine updated (FluidAudio 0.18.7): slightly more accurate on 48 kHz audio, and a damaged
  model file now gives an error instead of crashing. (#387)
- After a crash, a damaged audio file keeps the readable part and says how much. (#389)

## [0.12.0] - 2026-12-19

### Added
- **Name a recording any time**: while it records, or after, with every file renamed together. A
  meeting title from the calendar can name a one-click recording. (#357, #358)
- **Rename Speakers… opens a list of recent recordings**, so you can fix the speakers of any past
  one. (#29)

### Changed
- Re-detect keeps the names you typed when the voice clearly matches, and offers the others as
  suggestions. (#359)
- A second re-detect takes seconds instead of up to three minutes. (#341)
- Echo handling is more accurate: fewer false marks on headphones, and better at telling who spoke
  first. (#249, #252, #363, #365)
- Speaker detection uses about 300 MB less memory at its peak. (#376)
- If Apple's speech engine fails on a recording, the completion notice says so. (#223)

## [0.11.1] - 2026-11-11

### Fixed
- Optional echo cancellation now works from the first minute of a call. (#361)
- Transcription never downloads a model. One that fails to load now stops with an error and stays
  where it is. (#351)
- Settings' model update check reports an update only when a file Parley uses changed; Re-download
  Model replaces the old copy only once the new one is complete. (#349)
- The command-line `transcribe` no longer deletes the audio files you give it. (#362)

## [0.11.0] - 2026-10-31

### Added
- **Optional echo cancellation** for calls on speakers: removes the other side's voice from a copy
  of your microphone before transcribing. Off by default; your recording is untouched. (#342)

### Changed
- Processing needs about a quarter less memory and time (about 1.4 GB peak per 30 minutes instead
  of 1.9 GB). (#348)
- Optional setting to run speaker detection on the Neural Engine for lower memory.

## [0.10.0] - 2026-10-29

### Added
- **Parley offers to record when a meeting starts** (Zoom, Teams, Webex, Slack, Discord, or a
  meeting in a browser) and offers to stop when it ends. It never records or stops by itself.
  (#118)

### Fixed
- Far fewer false alarms on calls over AirPods: silence from a call app is no longer taken for a
  lost permission, and a brief rate change at hang-up no longer marks a call as compromised.
  (#308, #333)
- The microphone never switches to a closed MacBook's built-in mic. (#315)

### Changed
- Updated the speech and speaker engine (FluidAudio 0.17.7); speaker counts on some calls may
  differ from before. (#337)
- Stop finishes only once the transcript is shown. (#321)
- A recording's audio is protected from the storage limit from the moment it starts. (#294)

## [0.9.0] - 2026-10-07

### Changed
- **The interface picks up Apple's newer design.** No feature moved.
- **The storage limit now covers your whole recordings folder.** The first recording you finish
  after updating deletes the oldest audio until the folder is under your limit. Transcripts are
  never deleted. (#224)

### Fixed
- **A recording never fails silently.** A silent microphone, a gap, a failed write, a lost System
  Audio Recording permission or a stuck helper now raises an alarm during the recording. (#255)
- Bluetooth no longer corrupts a recording mid-call (audio at the wrong pitch). (#175)
- Stop always finishes on long recordings. (#226, #232)
- Mic-only recordings (such as a call on speakerphone) keep their audio. (#183)
- The microphone switcher no longer freezes the app. (#192)

### Added
- **Echo judged per voice**: a local voice that repeats the other side is flagged as echo, not
  shown as a participant. Flagged lines are marked, never deleted. (#242)
- **Fix a wrong speaker count** by re-running detection on one side at a number you state. (#201)
- The summary API key moved from the config file to the Keychain. (#214)
- After a crash, a chunked recording is put back together instead of starting over. (#135)

## [0.8.2] - 2026-07-15

### Fixed
- **Speaker labels on calls with three or more people were wrong**: every speaker was collapsed
  into one. On a four-person test meeting, 1 speaker was found; now 4. Re-run older recordings of
  such calls.
- Recording with AirPods no longer produces half-speed, choppy remote audio.
- Renaming speakers works: samples play for every speaker, the right voice plays after a rename,
  samples come from clean speech, Rename Speakers… stays available after a restart, and a failed
  save is reported.
- A speaker could be swapped for another for the rest of a meeting after a quiet 30 minutes.
- A part where speaker detection failed is marked "Unknown" instead of being given to someone.

## [0.8.1] - 2026-07-13

### Changed
- Updated the speech engine (FluidAudio 0.15.5) and the updater (Sparkle 2.9.4). No visible
  change.

## [0.8.0] - 2026-07-10

### Changed
- **A full interface redesign ("Quiet Confidence").** The menu is now a status panel with a live
  timer and a record button; Settings has tabs; Rename Speakers has one card per speaker; first
  run explains why Continue is disabled. Red now means recording or something really wrong.
- Recording, transcription and summaries are unchanged.

### Removed
- The Silence Detection setting, which did nothing.

### Fixed
- Settings no longer says "Saved" when a summary is on but has no endpoint.

## [0.7.1] - 2026-07-10

### Fixed
- Words at a speaker change could be given to the wrong person; segments are now split at the
  true word boundary. (#120)
- Rarely, two copies of Parley could start at once. (#109)
- Microphone and screen permissions now survive updates.
- Internal speaker IDs no longer appear in transcripts; system-only recordings compress to `.m4a`
  as usual.

## [0.7.0] - 2026-07-02

### Added
- **Automatic updates** with Sparkle. You are always asked before anything installs, never during
  a recording.
- **Core Audio capture option** (Settings), which also captures phone calls relayed through your
  Mac and some VoIP calls the default capture misses.

### Fixed
- Fragmented "Unknown" labels, and speaker labels that changed between chunks of a long recording.

## [0.6.5] - 2026-07-02

### Fixed
- Launching Parley could start two copies in the menu bar; exactly one now runs.

## [0.6.4] - 2026-06-30

### Fixed
- After an audio route change (such as connecting AirPods), a recording is trusted again only once
  real audio flows. A failure of system audio never stops your microphone.
- Duplicate "Local Local Speaker" labels; multi-chunk transcripts out of order.
- Leftover `.wav` files after system-only recordings.

### Added
- Summaries are dated to when you recorded; an About section; model files that are missing or
  corrupt are reported; speaker names and paths are hidden in system logs.

### Known limitation
- Phone calls answered on the Mac were not captured on the remote side (fixed in 0.7.0).

## [0.6.2] - 2026-06-26

### Fixed
- **Bluetooth route changes no longer lose audio.** The microphone now runs separately from system
  audio, follows the system default device, and a helper crash loses no audio.
- A harmless stream stop restarts in place instead of looking like a crash.

### Added
- **Meeting summaries** with an OpenAI-compatible or LM Studio endpoint.
- **Echo dedup**: lines your microphone picked up from the other side are detected.
- Diagnostics file beside a recording only when something went wrong.

## [0.6.0] - 2026-04-04

### Added
- **Chunked recording**: long calls are processed in parts (30 minutes by default) while you keep
  recording, with consistent speakers across parts and one merged transcript.
- **AAC archive** of each recording, with a storage limit in hours that removes the oldest audio
  first and never a transcript.
- Better crash recovery.

## [0.5.0] - 2026-04-03

### Added
- **Crash recovery**: Parley relaunches itself and keeps recording.
- **Noise filter** that keeps hold music and keyboard clicks out of speaker labels.
- Always-visible microphone name in the menu, and models downloaded only during setup.

### Removed
- The whisper.cpp engine, which was slow and unreliable.

## [0.4.0] - 2026-04-02

### Added
- Native Mac app bundle, so permissions persist.
- Switch microphone mid-recording; error visibility and system logging.

## [0.3.0] - 2026-03-30

### Changed
- Moved to a native SwiftUI interface.

## [0.2.0-alpha] - 2026-03-29 (alpha)

- First public alpha: a rudimentary interface over Swift audio capture.

[Unreleased]: https://github.com/fmasi/parley/compare/v0.13.0-beta.2...HEAD
[0.13.0-beta.2]: https://github.com/fmasi/parley/releases/tag/v0.13.0-beta.2
[0.13.0-beta.1]: https://github.com/fmasi/parley/releases/tag/v0.13.0-beta.1
[0.12.0]: https://github.com/fmasi/parley/releases/tag/v0.12.0
[0.11.1]: https://github.com/fmasi/parley/releases/tag/v0.11.1
[0.11.0]: https://github.com/fmasi/parley/releases/tag/v0.11.0
[0.10.0]: https://github.com/fmasi/parley/releases/tag/v0.10.0
[0.9.0]: https://github.com/fmasi/parley/releases/tag/v0.9.0
[0.8.2]: https://github.com/fmasi/parley/releases/tag/v0.8.2
[0.8.1]: https://github.com/fmasi/parley/releases/tag/v0.8.1
[0.8.0]: https://github.com/fmasi/parley/releases/tag/v0.8.0
[0.7.1]: https://github.com/fmasi/parley/releases/tag/v0.7.1
[0.7.0]: https://github.com/fmasi/parley/releases/tag/v0.7.0
[0.6.5]: https://github.com/fmasi/parley/releases/tag/v0.6.5
[0.6.4]: https://github.com/fmasi/parley/releases/tag/v0.6.4
[0.6.2]: https://github.com/fmasi/parley/releases/tag/v0.6.2
[0.6.0]: https://github.com/fmasi/parley/releases/tag/v0.6.0
[0.5.0]: https://github.com/fmasi/parley/releases/tag/v0.5.0
[0.4.0]: https://github.com/fmasi/parley/releases/tag/v0.4.0
[0.3.0]: https://github.com/fmasi/parley/releases/tag/v0.3.0
[0.2.0-alpha]: https://github.com/fmasi/parley/releases/tag/v0.2.0-alpha
