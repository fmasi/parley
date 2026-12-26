# Meeting screenshots (spec, #209)

Status: draft for the owner, 2026-12-26. No code yet. Every decision that is the owner's is marked
**OWNER:**. Everything else is a recommendation the builder follows unless the owner says otherwise.

## 1. What and why

During a recording the user presses a shortcut (or clicks a menu row) and Parley saves an image of one
window, usually the call app with the shared screen in it. The image sits beside the recording, carries
its place on the transcript's timeline, and shows up at that line in the Meetings window. The point is
visual context for "what was said": the slide, the diagram, the number on the shared spreadsheet.

It is not screen recording. It takes one image per press, only while Parley records, and only of what
the user pointed at.

Rules this has to keep (AGENTS.md):

- **The audio comes first.** Nothing here runs on the capture helper, the audio queue or the XPC path.
  A screenshot that fails never affects the recording, and Parley makes no sound when it takes one (the
  tap would record that sound into the remote track and the mic into the local one).
- **Airgap.** Screenshots never leave the Mac. They are not served over MCP and not sent to a summary
  endpoint (§7).
- **Data.** Screenshots are part of the record. The storage limit never deletes them (§5.3).
- **No silent loss.** A press that saved nothing says so where the user can see it, and the record
  lists it.

## 2. Capture API

### 2.1 What the SDK offers (checked against the headers, Xcode 27.3, MacOSX.sdk)

Parley's deployment target is macOS 15.0.

| API | Availability | Use |
|---|---|---|
| `SCScreenshotManager` (class) | macOS 14.0 | the entry point |
| `SCScreenshotManager.captureImage(contentFilter:configuration:)` → `CGImage` | macOS 14.0 | **the path for v1**: an `SCContentFilter` + `SCStreamConfiguration` |
| `SCScreenshotManager.captureSampleBuffer(contentFilter:configuration:)` | macOS 14.0 | not needed |
| `SCScreenshotManager.captureImage(in: CGRect)` | macOS 15.2 | a rectangle of the screen; not needed |
| `SCScreenshotConfiguration`, `SCScreenshotOutput`, `captureScreenshot(contentFilter:configuration:)`, `captureScreenshot(rect:configuration:)` | macOS 26.0 | HDR/SDR output, `contentType` (HEIC, JPEG, PNG) and `fileURL` (writes the file itself), `ignoreShadows…`, `includeChildWindows` |
| `SCContentFilter(desktopIndependentWindow:)` | macOS 12.3 | one window, whatever covers it |
| `SCContentFilter(display:excludingApplications:exceptingWindows:)` | macOS 12.3 | a whole display minus Parley |
| `SCShareableContent.excludingDesktopWindows(_:onScreenWindowsOnly:)` | macOS 12.3 | the window list (`SCWindow`: `windowID`, `frame`, `windowLayer`, `owningApplication`, `isOnScreen`, `isActive` 13.1) |
| `SCShareableContent.info(for:)` → `contentRect`, `pointPixelScale` | macOS 14.0 | the pixel size to ask for |
| `SCStreamConfiguration.captureResolution`, `ignoreShadowsSingleWindow`, `shouldBeOpaque` | macOS 14.0 | full-resolution, no shadow |
| `SCContentSharingPicker` | macOS 14.0 (`isAvailable` 27.0) | the system window picker (§3.4) |
| `CGWindowListCreateImage` | `SCREEN_CAPTURE_OBSOLETE(10.5, 14.0, 15.0)` | **obsolete on our floor: not an option** |

Recommendation: one code path on `captureImage(contentFilter:configuration:)` (macOS 14+), and encode
the `CGImage` ourselves with ImageIO (`CGImageDestination`, `public.heic`). The macOS 26 API would save
the file for us and give HDR, but it would mean two paths behind `#available` for no gain to the record.
Revisit when the floor reaches 26.

### 2.2 Who captures

The **app** process (`TranscriberApp`), not the capture helper. The helper owns the audio devices and
is held to the real-time rules. A screenshot is a UI action and its TCC grant (Screen Recording)
belongs to the host app anyway (gotcha 70's finding for the tap holds for ScreenCaptureKit too: the
app is the responsible process). The work runs off the main actor: list windows, pick, capture,
encode, write. The main actor only receives the trigger and shows the confirmation.

### 2.3 Which window

The target is decided by a pure function in Core, `ScreenshotTargetPicker`, from a snapshot of the
window list (ids, frames, layers, owners' bundle ids, on screen), the pointer location, the frontmost
app, Parley's own pid, and the bundle ids holding the mic (`CaptureSnapshot.capturingBundleIDs` from
`MeetingSensor` when sensing is on). Three candidates were considered:

1. **The call app's window** (classify owners with `MeetingApps.classify`, take the largest normal
   window of the family that holds the mic). Good for Zoom and Teams. Weak for browsers: Meet in Chrome
   is classified as "Chrome", and the largest Chrome window may be the wrong one. Also wrong when the
   thing worth capturing is a document the user has open beside the call.
2. **The frontmost window.** Simple, but during a call the frontmost app is often Parley's menu, a
   notes app or a browser tab unrelated to the call.
3. **The window under the pointer.** Explainable in one sentence ("Parley takes the window your pointer
   is on") and correct on a second display without any heuristics. It needs the pointer to be on the
   target, which is natural with a mouse-button trigger and usually true with a keyboard shortcut.

**Recommended rule, in order:**

1. The topmost normal window (layer 0, on screen, not Parley's, not the menu bar or Dock) under the
   pointer.
2. If the pointer is on Parley's own UI, the desktop, the menu bar or the Dock (the menu row trigger
   always lands here): the largest on-screen normal window of the meeting app holding the mic; if
   nothing holds it or sensing is off, of any `MeetingApps` family.
3. Otherwise: the whole display under the pointer, excluding Parley's windows.

The record says which rule chose the target (`target.rule`: `pointer`, `meeting_app`, `display`).

**OWNER:** pointer-first (recommended) or call-app-first. A second shortcut for "the whole display"
can come later if the owner wants it.

Window capture (`desktopIndependentWindow`) has a privacy benefit over display capture: notification
banners, other apps and Parley's own panels are separate windows and are not in the image (§8).

### 2.4 Multi-display and scale

- `NSEvent.mouseLocation` is in Cocoa coordinates (origin bottom-left of the primary display);
  `SCWindow.frame` and `SCDisplay.frame` are in Quartz global coordinates (origin top-left of the
  primary display). The conversion is pure (`ScreenGeometry.quartzPoint(cocoa:primaryHeight:)`) and
  tested with displays left, right, above and below the primary, and with negative origins.
- Ask for pixels, not points: `width/height = contentRect × pointPixelScale` from
  `SCShareableContent.info(for:)`, `captureResolution = .best`. A window that spans two displays of
  different scales is captured at the scale `info(for:)` reports.
- Cap the long edge (default 3840 px, downscaled with ImageIO when larger). A full-screen window on a
  5K display is 5120×2880; capped it reads the same for slides and halves the file.
  **OWNER:** the cap (3840 recommended; "none" is an option).
- Full-screen Spaces: a full-screen Zoom window on its own Space is on screen while that Space is
  shown. A window on another Space is not under the pointer and not "on screen"; rule 2 skips it.
  Device test.
- Cursor: hidden (`showsCursor = false`). It covers content and says nothing.

## 3. Trigger

### 3.1 Options and what each costs in TCC

| Trigger | API | Permission it adds | Notes |
|---|---|---|---|
| Global keyboard shortcut | Carbon `RegisterEventHotKey` (HIToolbox; available since 10.0, not deprecated in the SDK) | **none** | Consumes the key combination (the front app does not see it). Since macOS 15, combinations whose only modifiers are ⌥ or ⌥⇧ are refused (a keylogging guard): require ⌘ or ⌃. Verify on 15, 26 and 27 in M0. |
| Global keyboard monitor | `NSEvent.addGlobalMonitorForEvents(.keyDown)` | **Accessibility** (header: "Key-related events may only be monitored if accessibility is enabled or if your application is trusted for accessibility access") | Observes only, cannot consume: the keystroke also reaches the call app. No advantage over Carbon. Rejected. |
| Event tap | `CGEvent.tapCreate` | listen-only: **Input Monitoring** (`CGPreflightListenEventAccess`); active (to consume): **Accessibility** | Sees every key and click system-wide. A large grant for a meeting recorder to ask for. Rejected for v1. |
| Menu row "Take Screenshot" | `MenuView` | none | Always available while recording, no setup. The pointer is on Parley's panel, so the target comes from rule 2. |
| Meeting island | `MeetingIslandView` | none | The recording island withdraws for good ~20 s after a one-click start (#358, owner decision), so it is not a surface that is there when the slide appears. Not a trigger. |
| Extra mouse button | `NSEvent.addGlobalMonitorForEvents(.otherMouseDown)` | none for mouse events (the header restricts key events only; verify in M0) | Cannot consume: buttons 4 and 5 also go to the app under the pointer, and in a browser they mean Back/Forward. A Meet call in Chrome would navigate away from the call. **Unsafe; rejected.** |
| Extra mouse button, consumed | active event tap on `otherMouseDown` | **Accessibility** | Safe for the call, costs the grant above. Later milestone at most (§11, M5). |

Mouse buttons without a grant: the user maps the button to Parley's keyboard shortcut in their mouse's
own software (Logi Options+, SteerMouse, BetterTouchTool, the vendor's app). Parley sees a keyboard
shortcut, consumed by Carbon, and the button never reaches the browser. Settings says this in one line.

### 3.2 Recommendation

**Carbon `RegisterEventHotKey` plus the menu row. The only permission the feature adds is Screen
Recording (for the image itself); the trigger adds none.** Mouse buttons through the mouse's own
software.

- The shortcut is registered when a recording starts and unregistered when it stops (and while an
  import runs, never). Outside a recording the combination belongs to whoever else wants it, and an
  idle Parley holds nothing (zero idle cost, feedback "always-running footprint").
- Registered with `kEventHotKeyExclusive`. A registration that fails (`eventHotKeyExistsErr`, another
  app holds it exclusively) is said once at the recording's start in the menu ("Screenshot shortcut ⌃⌥⌘S
  is taken by another app"); the menu row still works.
- The shortcut is set in Settings with a recorder field. `ScreenshotShortcut` (Core, pure) validates it:
  at least ⌘ or ⌃, not a system screenshot combination (⌘⇧3/4/5/6), not ⌘Q/⌘W/⌘Tab/⌘Space.
- A press is debounced (one shot per 1 s; a held key repeats `kEventHotKeyPressed` only once, but a stuck
  key or a mouse macro must not fill the disk) and capped per recording (§5.4).

**OWNER:** the default combination. Candidates: ⌃⌥⌘S (free in Zoom, Teams, Meet and macOS as far as
known; to check in M0) or none until the user sets one (safer, but users who never open Settings would
only have the menu row). Recommended: ⌃⌥⌘S, shown in the menu row so it is discoverable.

**OWNER:** whether the feature is on by default. Recommended **off**: it adds a TCC grant, and it captures
other people's content (§8). The Settings toggle asks for Screen Recording when turned on.

### 3.3 Screen Recording, the one grant

- Parley already lists Screen Recording in `CaptureReadiness`, but only for the legacy ScreenCaptureKit
  audio path (to be retired in #221). For screenshots it is optional and requested from Settings when
  the user turns the feature on, like Calendar, never at Setup (gotcha 12). It must **never** become a
  requirement for recording: `CaptureReadiness.required(for:)` stays as it is, and the repair window
  does not list it for a tap user. A test pins this.
- Denied or revoked: a press saves nothing and the confirmation says "Screenshot not taken: Screen
  Recording is off for Parley" with an Open Settings button. The recording is untouched. The source of
  truth is the capture's own error (`SCStreamError.userDeclined`), not `CGPreflightScreenCaptureAccess`,
  which may cache its answer per process the way `TCCAccessPreflight` does (gotcha 70; verify in M0).
- macOS 15 asks again periodically ("…is requesting to bypass the system private window picker and
  directly access your screen and audio"), monthly since 15.1. If that dialog can appear mid-call, on a
  shared screen, that is a real cost. M0 measures when it appears on 15, 26 and 27 (at a capture? at
  launch?) and whether `SCScreenshotManager` triggers it like a stream does.
- macOS shows its screen-capture indicator in the menu bar while it captures. For a screenshot that is
  a brief flash; it is honest and stays.

### 3.4 The alternative without a persistent grant (M0 spike)

`SCContentSharingPicker` lets the user pick a window in the system's own picker. Apps using the picker
may not need the Screen Recording grant at all, and are not shown the periodic bypass prompt. If M0
confirms both, and confirms that `SCScreenshotManager` accepts the picker's filter, there is a second
mode: at the first press of a recording Parley opens the picker, the user picks the call window once, and
every later press captures that window with no TCC entry. It loses the pointer rule (the window is fixed
for the recording). **OWNER:** after M0, grant mode (recommended for v1, simpler, follows the pointer),
picker mode, or both.

### 3.5 Confirmation

No sound (§1). A small non-activating panel near the top centre, the island's position, for 1.5 s:
a thumbnail of the image, "Screenshot 3 · Zoom" and the recording time ("12:34"). The menu-bar icon
pulses once and the menu shows the count ("3 screenshots"). A failed press shows the same panel with the
reason and stays until dismissed or 6 s.

The panel opens after the capture, so it is never in the image; window capture excludes it anyway, and
display capture excludes Parley's windows.

**OWNER:** whether the confirmation may be seen by the other participants when the user shares their
whole screen. With `sharingType = .none` (what the island does) they would not see it, but the island's
own note says that is unverified for ScreenCaptureKit-based sharing, and macOS 15+ is reported to ignore
it there. Recommended: do not try to hide it; a participant seeing "Screenshot 3" is the honest outcome.

## 4. Timing: the place on the timeline

Transcript lines are placed at `elapsed = (chunk.startTime − meetingStart) + segment.start`
(`TranscriptMerger.merge`), where `chunk.startTime` comes from `ChunkRotator`'s `MonotonicWallClock`.
A screenshot is placed by the same formula, so it lines up with the words exactly as well as the words
line up with each other:

- At the press, on the main actor, before anything else: read `rotator.currentChunkInfo` (index, start)
  and the rotator's clock now. Store `chunk` = index and `chunk_offset_seconds` = now − chunk start. This
  is taken when the key was pressed, not when the image was written (capture + encode take ~100–400 ms).
- At finalize: `offset_seconds = (chunk.startTime − meetingStart) + chunk_offset_seconds`, with the
  `startTime` of the processed chunk, exactly as the merger does.
- A relaunch that resumes the session re-anchors the clock (`ChunkRotator`'s convenience init, C10).
  Because a shot is stored relative to its own chunk's start, the re-anchor cannot move it.
- A press during a capture gap (helper restart) is kept at its time; there are no words there. The
  Meetings window shows it between the lines around the gap.
- A press in the last ~second before a rotation can read the old chunk while the image lands after the
  rotation. Harmless: the offset is from the moment read.

`ScreenshotTimeline` (Core, pure) does the arithmetic and is tested against `TranscriptMerger` on the same
chunk list, so the two can never disagree.

## 5. Storage

### 5.1 Names and place

In the session's day folder, beside the audio, one file per shot:

```
093000-weekly.shot-001.heic
093000-weekly.shot-002.heic
093000-weekly.shots.jsonl      (while recording; §6)
```

`<id>.shot-<NNN>.heic` is already one of the session's files by `SessionRenamer.belongs` (`<id>.<anything>`),
so a rename moves the images with no change to the rule (a test pins it). The number has three digits,
more when a recording exceeds 999 (sorted numerically, not by name). The write is `<name>.tmp`, fsync,
rename (`belongs` already ignores `.tmp`).

Flat files, not a `<id>.shots/` folder: the renamer, the rollback and the `.tmp` checks are file by file
today. **OWNER:** flat (recommended) or a folder per recording (tidier in Finder; the renamer would need a
directory move with its own rollback).

Nothing else that walks the folder is affected: `PastRecordings`, `LibraryReconcile` and `MeetingKey` look
at `.json` only; `StorageManager` at `.m4a` only.

### 5.2 Format and size

HEIC through ImageIO (`kCGImageDestinationLossyCompressionQuality` 0.8; the hardware encoder on Apple
Silicon). Expected 0.3–1 MB per shot at 3840 px for slides and screens (to measure in M0 on the M1 Air,
with the encode time). PNG is lossless but 3–10 MB per shot of a busy screen.

**OWNER:** HEIC (recommended) or PNG. The audio is the record; the image is context, and text on a slide
is as legible in HEIC at 0.8.

Each image's SHA-256 is recorded (§6). The images can then be checked against the transcript later, in
keeping with the courtroom-grade record.

### 5.3 The storage limit

Screenshots are treated **like transcripts, not archives**: `StorageManager` never deletes them. They are
small next to audio (a heavy meeting: 30 shots ≈ 20 MB; an hour of AAC ≈ 60 MB), and they are content the
user chose to keep, one at a time. `StorageManager` already deletes `.m4a` only; a test pins that a `.heic`
next to a candidate archive survives a pass.

**OWNER:** never deleted (recommended), or counted into the limit and deleted with the archive of the same
session. The second would mean the limit is no longer "hours of audio" and needs its own setting.

### 5.4 Limits

- Refused below `DiskSpaceCheck`'s "rotation is low" threshold: the disk is the audio's first. The panel
  says "Screenshot not taken: disk almost full".
- At most 500 per recording (`screenshot_max_per_recording`); the 501st says so.
- A write bounded on the folder's `FolderReads` queue (10 s, as the other folder writes). A share that does
  not answer: "Screenshot not saved" and an entry in `refused`.

## 6. Crash recovery and the record

### 6.1 While recording: the journal

Each shot appends one JSON line to `<id>.shots.jsonl` after its image is renamed into place (so a line
never names an image that is not there):

```json
{"v":1,"n":3,"file":"093000-weekly.shot-003.heic","chunk":1,"chunk_offset_seconds":123.456,
 "captured_at":"2026-12-26T09:42:34.210Z","trigger":"hotkey","rule":"pointer",
 "app":"us.zoom.xos","pixels":[3840,2160],"bytes":512340,"sha256":"…","format":"heic"}
```

A failed press appends `{"v":1,"refused":"screen_recording_denied","chunk":1,"chunk_offset_seconds":…}`.
`captured_at` is the rotator's clock (display only). Written with `O_APPEND`, one `write` per line, fsync,
a torn last line closed with a newline first (the `AgentAccessLog` pattern), off main on the folder's queue.

Why a journal and not `session.json`: `session.json` is the chunk pipeline's, rewritten by many writers; a
second writer for a UI action would contend with it. The journal is one writer, append only, and its name
already belongs to the session (renamed with it, never matched as a transcript).

### 6.2 The recovery file

No change to `recording.json`. The sentinel already says where the session is; the journal is found by
the session id. The screenshot count says nothing about liveness.

### 6.3 Finalize and salvage

At finalize (a Stop and every salvage path: `ChunkedSessionRecovery`, `finalizeAbandonedSession`), the
journal is read (`ScreenshotJournal.read`: unknown `v` kept aside, a torn line skipped and counted), folded
into `metadata.screenshots` with the offsets from §4, and deleted once the transcript is written, like the
live diagnostic log. An image with no journal line (a crash between the rename and the append) is listed
with `time_source: "file_date"` (its creation date minus `meetingStart`) and marked approximate. A journal
line whose chunk was never processed (lost to a crash) keeps `offset_seconds` from its chunk's start in
`session.json` when known, else `time_source: "unplaced"`; it is shown at the end, never dropped.

A Stop that renames the session (the pending name, #358) runs after the transcript is written, so the
journal is folded first and the renamer moves the images with everything else.

### 6.4 In the transcript

```json
"metadata": {
  "screenshots": {
    "version": 1,
    "items": [
      {"n": 3, "file": "093000-weekly.shot-003.heic", "offset_seconds": 1923.456, "time_source": "clock",
       "trigger": "hotkey", "rule": "pointer", "app": "us.zoom.xos",
       "pixels": [3840, 2160], "bytes": 512340, "sha256": "…", "format": "heic"}
    ],
    "refused": [{"offset_seconds": 2011.2, "reason": "screen_recording_denied"}],
    "journal_lines_skipped": 0
  }
}
```

- The line a shot belongs to is not stored. It is computed when read (`ScreenshotPlacement.line`: the
  visible line whose span holds the offset, else the last visible line that starts before it). A re-detect
  relabels lines and hidden flags can change, so a stored ordinal would go stale.
- No window title is stored or logged: titles hold meeting names, document names, sometimes email
  subjects. The app's bundle id is enough to say "Zoom".
- `SessionRenamer` rewrites `items[].file` like `audio_files` (a test).
- `TranscriptRediarizer` and every later writer of the transcript (`TranscriptDisclosure`, the storage
  mark, speaker rename) carry `metadata.screenshots` as they found it. A test per writer.
- A screenshot whose file is gone is shown as "Screenshot missing", never hidden.

## 7. Where screenshots are shown, and where they never go

| Place | v1 |
|---|---|
| Meetings window detail | **Yes.** A thumbnail at its line, with the time; click opens it in Quick Look; "Reveal in Finder". Thumbnails made off main with `CGImageSourceCreateThumbnailAtIndex`, bounded on the window's `FolderReads`. The header says "3 screenshots". A line's Play still plays from the line. |
| Library index | The count only (`MeetingRecord`, `rulesVersion` bumped). No image, no OCR text. |
| Rename dialog | **No.** It is about voices. **OWNER:** whether a thumbnail strip would help identify speakers (it might: a video tile with a name). |
| Completion notice | "3 screenshots" in the body. |
| Summary, endpoint route | **Never.** Not the images, not text read from them. |
| Summary, on-device route | **No in v1.** The macOS 27 SDK's FoundationModels has `Transcript.ImageAttachment` (`@available(macOS 27.0)`), so Apple's on-device model can take images from 27 on; macOS 15 and 26 cannot. A later milestone could give the on-device summary the images (27+) or on-device OCR text (Vision, any version) as context (§11, M6). **OWNER:** whether, and which, then. Any text read from an image that reaches an endpoint would be a new transmission and would need its own disclosure stamp; the recommendation is that it never does. |
| MCP server | **No images, ever, unless the owner decides otherwise.** AGENTS.md's airgap says "no audio"; this spec adds "no images" to that sentence. `get_meeting` may say `screenshot_count` (a metadata read, logged like the others). **OWNER:** the count, or nothing at all. |
| CLI | `transcribe` of a file has no screenshots. Nothing to add. |
| "Transcribe a File…" | No screenshots (no recording running, the shortcut is not registered). |

## 8. Privacy

- Screenshots hold other people's content: their faces on video tiles, their slides, their shared
  documents, sometimes their chat. Parley's audio recording already raises the consent question; images
  add to it. The Settings toggle says, once, when turned on: "Screenshots capture what other people
  share and show. Take them only where you are allowed to."
- They stay on the Mac, in the recordings folder, like the audio (backups included, as for audio).
- Window capture keeps out notifications, other apps and Parley's own panels. Display capture (rule 3)
  keeps out Parley only; it says so in the confirmation ("whole display").
- Windows a vendor marks as not shareable (`NSWindow.sharingType = .none`, some password managers and DRM
  players) come out blank or missing; that is the vendor's choice and Parley does not work around it.
- No face detection or recognition runs on screenshots, now or later, without a spec of its own: it would
  be biometric processing (AGENTS.md's voice-print rules are the model).
- Logs: counts, rule, format, sizes and failure reasons `.public`; the target app's bundle id `.public`
  (it is an app, not a person); file names and paths `.sensitive`; window titles never logged.
- The journal and the metadata hold no window titles and no text from the image.

## 9. Code layout

Core (`TranscriberCore`, tested with fakes):

- `ScreenshotTypes.swift`: `ScreenshotRecord`, `ScreenshotRefusal`, `ScreenshotTarget` (`window(id)` /
  `display(id)` + `rule`), `ScreenshotTrigger`.
- `ScreenshotTargetPicker.swift`: §2.3's rule over a `WindowSnapshot` value.
- `ScreenGeometry.swift`: Cocoa ↔ Quartz, display under a point, pixel size and the cap.
- `ScreenshotShortcut.swift`: the combination, its validation, its display string.
- `ScreenshotPolicy.swift`: may a press be taken now (phase recording, feature on, debounce, cap, disk).
- `ScreenshotJournal.swift`: append (through an `IO` seam), read, torn lines.
- `ScreenshotTimeline.swift`: §4; `ScreenshotPlacement.swift`: offset → line.
- `ScreenshotMetadata.swift`: the fold into `metadata.screenshots`; `SessionRenamer`'s rewrite; the carry
  for the transcript's other writers.
- `ScreenshotCapturing` (protocol seam): `windows() async throws -> WindowSnapshot`,
  `capture(_ target:, maxLongEdge:) async throws -> CGImage`. `ScreenshotEncoder` (ImageIO, in Core: it is
  CoreGraphics and ImageIO only, testable on a synthetic `CGImage`).

App (`TranscriberApp`, thin):

- `Services/ScreenshotHotkey.swift`: Carbon registration while recording.
- `Services/ScreenCaptureKitScreenshots.swift`: the `ScreenshotCapturing` implementation.
- `Services/ScreenshotController.swift`: trigger → policy → pick → capture → encode → write → journal →
  confirmation.
- `Views/ScreenshotConfirmationView.swift` + its panel; the menu row; Settings → Screenshots (toggle,
  shortcut recorder, permission state, the mouse-software note).
- `Views/MeetingDetailView.swift`: thumbnails at their lines.

Config: `screenshots` (`off` default / `on`), `screenshot_shortcut`, `screenshot_format` (`heic` / `png`),
`screenshot_max_long_edge` (3840), `screenshot_max_per_recording` (500). Read tolerantly: anything unknown
is `off` / the default. Docs move with the code: `docs/parameters.md`, the CLAUDE.md file map,
`docs/pipeline.md` "Files beside the recording", the checklist.

## 10. Test plan

Unit (Swift Testing, `SwiftTests/TranscriberTests/`, red first):

- **Target picker**: pointer on a Zoom window → it; on a window behind another → the topmost; on Parley's
  panel / desktop / menu bar / Dock → the meeting app holding the mic → any meeting family → the display;
  a minimized or other-Space window is never picked; Parley's windows never picked; two Chrome windows
  (largest wins); sensing off.
- **Geometry**: displays left/right/above/below with negative origins; mixed scales; a window across two
  displays; the cap (exact, above, below; aspect kept).
- **Shortcut**: ⌥-only and ⌥⇧-only refused; ⌘⇧3/4/5/6 refused; ⌃⌥⌘S accepted; round-trip of the config
  string; unknown string reads as none.
- **Policy**: refused when not recording, during an import, while starting or transcribing, feature off,
  inside the debounce, at the cap, below the disk threshold.
- **Journal**: append/read round trip; torn last line closed and skipped; a line before its image never
  written (order enforced through the seam); unknown version kept aside; refusal lines.
- **Timeline**: equals `TranscriptMerger`'s placement on the same chunks; a resumed session (re-anchored
  clock) keeps offsets; a shot in a gap; a shot whose chunk was lost.
- **Placement**: inside a line, between lines, before the first, after the last, flagged lines skipped.
- **Metadata**: fold; `file_date` fallback for an image with no line; missing file listed;
  `SessionRenamer.belongs` takes `<id>.shot-001.heic` and `<id>.shots.jsonl` and not another session's;
  the renamer rewrites `items[].file`; rediarize, disclosure stamp, storage mark and speaker rename keep the
  block.
- **Storage**: a pass never deletes a `.heic`.
- **Airgap guards**: the summary prompt with screenshots equals the prompt without (snapshot); the MCP
  golden (`fixtures/mcp-tools.golden.json`) has no image field beyond the count, if any;
  `CaptureReadiness.required(for: .coreAudioTap)` never contains Screen Recording.
- **Encoder**: a synthetic `CGImage` encodes to HEIC/PNG of the right size; SHA-256 of the written bytes.

Device (scripts/test-checklist.md, the measurement in the PR):

- Zoom (native) with a shared screen, Teams, Meet in Chrome, Meet in Safari; full-screen Spaces.
- Two displays, Retina + external 1×, the call on the external.
- Screen Recording not granted, granted, revoked mid-recording (the recording must be untouched).
- The periodic macOS 15 prompt: when does it appear?
- Shortcut taken by another app; mouse button mapped in Logi Options+.
- Crash (kill -9) after three shots → relaunch → salvage keeps three, placed.
- Rename at Stop (pending name) moves the images and the journal is gone.
- On the M1 Air 8/16 GB: capture + encode time and peak memory per shot, file size; no audio overrun
  (`ioOverrun`) during a burst of 10 presses.

## 11. Milestones

- **M0, spike (throwaway app, no repo code).** Verify: Carbon hotkey modifier rules on 15/26/27; global
  mouse monitor without a grant; `SCScreenshotManager` with Screen Recording granted (prompt cadence,
  indicator); `SCContentSharingPicker` without the grant, and its filter in `SCScreenshotManager`; HEIC
  size and time on the M1 Air; whether `sharingType = .none` hides a panel from Zoom's screen share.
  Output: a dated note in `docs/benchmarks/`, and the owner's answers to §3.4 and §3.5.
- **M1, Core.** §9's Core files and §10's unit tests. No UI.
- **M2, capture.** Settings, the permission, the hotkey while recording, the menu row, capture, the
  journal, the confirmation.
- **M3, the record.** Finalize and salvage fold, renamer and writer carry, completion notice, the
  Meetings window's thumbnails, the library count.
- **M4, release.** Docs, checklist, device tests. Default off.
- **M5 (later; OWNER: whether).** Native extra mouse buttons through an active event tap (Accessibility).
- **M6 (later; OWNER: whether).** On-device OCR of screenshots (Vision) for search in the Meetings window,
  and images (macOS 27+ `ImageAttachment`) or OCR text as context for the on-device summary only.

## 12. App Store blockers

v1 adds none:

- `RegisterEventHotKey` works in a sandboxed app.
- ScreenCaptureKit screenshots with the Screen Recording grant are allowed in the Mac App Store (the grant
  must be justified in review).
- ImageIO, Quick Look: public, sandbox-safe.

M5 would add one row to `docs/app-store-blockers.md`: an active `CGEventTap` needs Accessibility, which a
sandboxed app cannot be granted; the alternative is the keyboard shortcut mapped in the mouse's software.
The row goes in the PR that adds the tap.

## 13. Owner decisions, in one list

1. OWNER: Target rule: pointer first (recommended) or call app first (§2.3).
2. OWNER: Long-edge cap: 3840 px (recommended) or none (§2.4).
3. OWNER: Default shortcut: ⌃⌥⌘S (recommended) or none until set (§3.2).
4. OWNER: Feature on by default: off (recommended) (§3.2).
5. OWNER: After M0: grant mode (recommended), picker mode, or both (§3.4).
6. OWNER: Hide the confirmation from a screen share or not (recommended: don't try) (§3.5).
7. OWNER: Flat files (recommended) or a folder per recording (§5.1).
8. OWNER: HEIC (recommended) or PNG (§5.2).
9. OWNER: Screenshots never deleted by the storage limit (recommended) or deleted with the archive (§5.3).
10. OWNER: Thumbnails in the rename dialog (recommended: no) (§7).
11. OWNER: On-device OCR / summary context later (§7, M6).
12. OWNER: MCP: the count only (recommended) or nothing (§7).
13. OWNER: Native mouse buttons through Accessibility later (M5).
