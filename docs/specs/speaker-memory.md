# Speaker memory — "Name someone once" (v0.13, #68; relates to #161)

Status: build-ready spec, 2026-12-16. Written against `main` c44c44d (FluidAudio 0.18.3).
Every threshold marked *provisional* is replaced by the calibration PR (§6) before auto-naming is on.

## 1. What was checked in the code first

- The final transcript holds **no embeddings**. Per-chunk centroids live in `session.json`
  (`ProcessedChunk.speakerDatabase` / `localSpeakerDatabase`, keyed by chunk-local label) and are gone after finalize.
  `TranscriptRediarizer` says the same ("the transcript holds none").
- FluidAudio 0.18.3 already has `OfflineDiarizerManager.embedSpans(audioSource:spans:)`: one raw (not
  L2-normalised) 256-dim vector per time span, "the same kind of vector as `speakerDatabase` values".
  Parley does not call it yet.
- The diarizer model is pinned (`Repo.diarizer.revision`), so a model identity is cheap to state.
- The rename dialog already has a "Suggested:" row per speaker card (#359), `EchoNotice.Findings` to find
  echo voices, `SpeakerSampleLocator` to turn a line into (file, offset, channel), and `metadata.recorded_at`.
- The summary request is built from segments and `SummaryMetadata`, not from the metadata dictionary.

**Consequence, the main design decision:** a voice print is computed from the *final transcript plus its audio*
(`embedSpans` over chosen lines), not from the per-chunk databases. One code path then serves a new recording,
a past recording, a re-detected channel and a two-file CLI transcript, and it never touches the chunk↔global
label mapping (the bug cluster #161 describes).

## 2. User-visible behaviour and copy

### 2.1 Opt-in (off by default)
The first time the user saves a real name in the rename dialog, and has never been asked, a sheet:

> **Remember these voices?**
> Parley can keep a voice print of each person you name and recognise them in later recordings.
> A voice print is biometric data. It stays on this Mac, encrypted. It is never put in a transcript, a
> summary, a log or a backup. You can forget one person or everyone in Settings.
> Tell the people you record, as you do for the recording itself.
> [Not now] [Remember voices]

"Remember voices" turns the setting on and learns this recording's names at once. "Not now" is never asked again;
the toggle stays in Settings. Asked-once state follows the `MeetingDisclosure.shownKey` pattern.

### 2.2 Rename dialog
On open (setting on, audio on disk), a quiet line under the title: "Checking the voices Parley knows…" (≤ 30 s,
in the background; the dialog is usable meanwhile). Then, per speaker card:

| Tier | What the card shows | What is written |
|---|---|---|
| **Recognised** | field pre-filled "Anna"; note "Recognised by voice"; button **Not Anna** | on Save (default) |
| **Suggested** | field keeps its label; row "Sounds like:" with up to 3 name buttons | when the user clicks one and saves |
| nothing | as today | — |

- A field the user has focused or edited is never overwritten: a late "recognised" result shows as a suggestion.
- **Not Anna** puts the label back and shows "Parley will only suggest Anna until you confirm her again."
- Local-channel cards carry a checkbox **This is me**. One person is "me". Me is only ever matched on the mic
  channel; a remote voice that matches me is never named.
- An echo voice's card (the #244 notice) adds: "Not remembered: this looks like the other side's voice."
- Audio gone (storage limit): "This recording's audio is gone, so Parley can't check or learn its voices."
- No percentages anywhere. Confidence is the tier. The numbers go in the transcript's record (§4.5).

### 2.3 Learning and correcting (only on Save, only what the user saw)
Rule: **the store's prints from recording R are exactly R's saved names.** Each Save replaces R's contribution.
- Name kept or suggestion accepted → that person gains R's print (if it passes the quality gate) and one confirmation.
- Name changed away from a recognised or suggested person → that person gains nothing from R, counts one
  rejection and is **suggest-only** until the next confirmation. The typed name, if real, learns R's print.
- A later re-Save of the same recording with other names moves the print. Nothing learned stays wrong.
- Parley never learns from a match the user did not save. No self-reinforcement.
- Never learned: an echo voice, the unattributed label, a pipeline label ("Remote Speaker 2"), a speaker with
  too little clean speech, a cluster that sounds like two voices (§4.3 consistency).

### 2.4 Settings → new "Voices" section (Transcription tab)
- Toggle "Remember the voices of people I name". Help: "Voice prints are biometric data. They stay on this Mac,
  encrypted, and are left out of backups. Turning this off stops recognising and learning; saved voices stay
  until you forget them."
- List: name, "You" badge, recordings learned from, last heard (date). Per row: Rename… (to an existing name =
  merge, after a confirm), **Forget**. Below: **Forget everyone…** (confirm; deletes the file and its key).
- Forget acts at once; it does not wait for the tab's Save. Transcripts keep the names (a name is not a print).
- Status lines when they apply: "Parley's voice model changed. Each saved person needs naming once more." /
  "Saved voices could not be opened. Forget everyone to start again." / "500 people saved: forget some to add more."

### 2.5 Not in 0.13.0
No export or import (roadmap: "never shared"). No naming at the end of a recording without a Save (§11, question 1).
No CLI recognition (`rename-gui` gets it through the dialog).

## 3. Decisions asked for in the brief

**Auto-name vs suggest.** A row is *recognised* only when all hold; otherwise *suggested* at ≥ `suggest` (provisional 0.50):
1. score ≥ `auto` (provisional 0.70) and score − runner-up person ≥ `margin` (provisional 0.10);
2. the candidate print has ≥ 20 s of clean speech and passes the consistency gate;
3. the person has a print from the **same channel kind** (local/remote) — cross-channel is suggest-only;
4. the person is not on rejection hold, and has ≥ `auto_min_recordings` confirmed recordings (1, or 2 if §6 says so);
5. one person ↔ one row per recording (greedy by score, as `SpeakerReconciler`). If two rows both reach the
   suggest threshold for one person, neither is recognised (likely one voice split in two);
6. a person matched on the remote channel is never offered on the mic channel (bleed the echo check missed).
Score = cosine(candidate, mean of the person's L2-normalised prints). §6 compares it with max-of-prints.
Until the calibration report is merged the matcher cannot return *recognised* at all (a unit test pins it).

**Storage.** One encrypted file, one Keychain key, names + prints + counters, nothing else (§4.2).
A print exists only for a named person: unnamed speakers' prints are computed, compared and dropped.

**Where matching runs.** In 0.13.0: in the rename dialog — when it opens (after a recording, a salvage, or from
the past-recordings picker) and after a re-detect of a channel. Not in `ChunkProcessor`/finalize: the Stop path
stays untouched this week. The end-of-recording hook is PR E, behind `speaker_memory_apply: "at_finish"`.

**Echo and channels.** Labels with an `"echo"` verdict and both unattributed labels are skipped before any
audio is read. On the mic channel a print uses only lines that overlap no unflagged remote line (the far end
is silent), so a bleed cluster the echo check was too short to judge has almost no usable speech and is skipped.
Me is local-only; a remote row matching Me is recorded as `skipped: own_voice_on_remote` (#252's case).

**#161 first?** No. This design reads only final-transcript labels through existing helpers
(`SpeakerNameCarryOver.isPipelineLabel`, `SpeakerAssignment.unattributedLabel`, `EchoNotice.Findings.voice(forRow:)`)
and adds one small value type, `SpeakerRow {track, label}`, used by the new files only. It does not add to the
chunk/global string agreement #161 is about. #161 lands after, as its own PR (PR F), adopting `SpeakerRow`.
Rule for builders: no new prefix parsing of labels in the new code.

## 4. Design (all decision logic in `TranscriberCore`, app stays thin)

### 4.1 New files
| File | Role |
|---|---|
| `SpeakerMemoryTypes.swift` | `SpeakerRow`, `VoiceprintModelIdentity`, `Voiceprint`, `Person`, `CandidatePrint`, `SpeakerEmbedding` protocol |
| `VoiceprintStore.swift` | actor: load, people, `replaceContribution(of:with:)`, `reject`, `rename`, `forget`, `forgetEveryone`, status; seams `VoiceprintFile`, `KeychainStoring`, clock |
| `SpeakerMemoryPolicy.swift` | thresholds, caps, the config resolution (clamps), `calibration` (nil until §6 lands) |
| `SpeakerMatcher.swift` | pure: candidates × people × policy → `Decision` per row (§3) |
| `SpeakerPrintExtractor.swift` | `plan` (pure: which spans) and `extract` (read audio, embed, pool) |
| `SpeakerRecognizer.swift` | orchestrates extract → match → writes `metadata.speaker_recognition` under `TranscriptWrites` |
| `SpeakerEnrolment.swift` | pure plan from a Save (mapping + recognition + echo findings) and its application to the store |
| `SpeakerMemoryNotice.swift` | every string in §2 (as `EchoNotice` does), so copy is tested |
Changed: `FluidAudioDiarizer` (conforms to `SpeakerEmbedding`), `Config`/`ConfigManager`, `TranscriptRediarizer`
(drops the re-detected track's recognition entries), `RenameDialog`, `RenameWindowController`, `SettingsView`.

```swift
public struct SpeakerRow: Hashable, Sendable, Codable { public let track: String; public let label: String }

public struct VoiceprintModelIdentity: Codable, Equatable, Sendable {
    let provider: String   // "fluidaudio-offline-diarizer"
    let revision: String   // Repo.diarizer.revision
    let digest: String     // SHA-256 over FBank.mlmodelc + Embedding.mlmodelc (ModelManifest when present, else hashed once per process, off main)
    let dimension: Int     // 256
    let recipe: Int        // SpeakerPrintExtractor.recipeVersion: bump when span choice or pooling changes
}

public protocol SpeakerEmbedding: Sendable {
    func embeddingIdentity() async throws -> VoiceprintModelIdentity
    /// One vector per span of `audio` (16 kHz mono). Load-only: FluidAudio stays offline (#351).
    func embed(audio: [Float], spans: [Range<TimeInterval>]) async throws -> [[Float]]
}
```
Compute units (GPU / Neural Engine) are **not** part of the identity; §6 checks the two agree (cosine ≥ 0.99).

### 4.2 The store
- Path: `AppPaths.dataDirectory/voices/voiceprints.bin`, mode 0600 in a 0700 folder, `isExcludedFromBackup = true`,
  atomic replace. All I/O on the actor, never the main thread.
- Sealed with CryptoKit `AES.GCM`; the 256-bit key is in the Keychain (service `eu.fmasi.parley.voiceprints`),
  through `KeychainStoring` so tests use a fake. Plain content, Codable, snake_case:
  *(PR A, review note)* The key is stored `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. macOS honours
  that only in the data protection keychain; `KeychainStore` uses the file-based login keychain, where the
  attribute is stored and ignored: the key is not synced (the login keychain is not), but it is in a
  Time Machine backup of the login keychain, while the store's file is not. A debug build has its own key
  service (`.debug`) and its own file (`voiceprints.debug.bin`). The store keeps no cache: each call reads
  the file and key, each change is a read-modify-write under an `flock`, so two instances or two processes
  (the app and the CLI's `rename-gui`) never undo each other.
```json
{ "schema": 1, "revision": 42,
  "people": [ { "id": "<uuid>", "name": "Anna", "is_me": false, "created": "…", "last_heard": "…",
      "recordings": 3, "rejections": 0, "auto_hold": false,
      "prints": [ { "source": "<recording ref uuid>", "track": "remote", "seconds": 54.2, "consistency": 0.81,
                    "added": "…", "model": { …identity… }, "vector": "<base64 Float32 LE × 256>" } ] } ] }
```
- Same person = same name after trimming, case- and diacritic-insensitive. (Two people with one name: §8.)
- Caps: 8 prints per person (drop the oldest of the same track, never a track's last print), 500 people
  (a new person is refused and Settings says so; nobody is dropped silently). Worst case about 6 MB.
- Model change: prints whose `model` ≠ the current identity are kept but never compared; the person and name stay,
  the next confirmed naming replaces them. A person with no current print can only be learned, not matched.
- Unreadable (key missing, tag fails, bad JSON, newer schema): status `unreadable`. Nothing is overwritten, nothing
  is learned, Settings says so. Only "Forget everyone" starts a new file.
- Forget person: rewrite without them. Forget everyone: delete the file, then the key.
- `source` is a random UUID stamped in the transcript (`speaker_recognition.ref`), so it survives a session rename.

### 4.3 Extracting a print (`recipe` 1)
Since 2026-12-17 a new recording's prints are made while it is processed, not from its archive: §4.9 says
where each of the rules below runs. The rules are the same everywhere.

Per row of a diarized transcript (`metadata.diarization == true`), skipping echo voices, unattributed labels and
a mic row whose name is also on a row of the other side (`name_on_both_sides`, §4.9):
1. Lines: unflagged (`TranscriptAssembler.isFlagged`), ≥ 2.0 s, trimmed 0.15 s at each end; on the mic channel
   only lines overlapping no unflagged remote line. Only the lines `SpeakerSampleSelector` calls isolated (no
   other speaker of the same channel over them), longest first, taken until 60 s; a talked-over line is never
   taken, even when the isolated ones run out (PR B review). Under 10 s in all → `tooLittleSpeech`.
2. Each span resolved with `SpeakerSampleLocator.locate` (chunked archives L = mic / R = system, merged file, legacy
   two-file), read at 16 kHz mono through `Mono16kReader`; a span it cannot place is left out.
3. `embed` → L2-normalise each → mean weighted by seconds → L2-normalise = the print.
   `consistency` = mean cosine of each span vector to the print; below 0.50 (*provisional*) → `impure`: never
   learned, suggest-only.
Learning needs ≥ 20 s and consistency; recognising needs ≥ 20 s; suggesting needs ≥ 10 s.
The dialog does not extract (§4.9): it reads the recording's prints from the store
(`VoiceprintStore.prints(of: ref)`) and names them at Save.

### 4.4 Recognising
`SpeakerRecognizer.recognise(transcriptAt:tracks:store:embedder:policy:) async -> Recognition`, bounded with
`withDeadline` (30 s). Never throws to the dialog; a failure is a status in the record and a log line in counts.
After a re-detect, `TranscriptRediarizer` removes that track's entries and the dialog runs the recogniser for that
track once the rows reload. `SpeakerNameCarryOver` wins: recognition only fills fields still holding a pipeline
label, and a recognised name already carried onto another row becomes a suggestion.

### 4.5 The transcript's record (no vectors, no names of people who were not confirmed)
```json
"speaker_recognition": { "ref": "<uuid>", "model": "<identity hash, 12 hex>", "ran_at": "…",
  "thresholds": { "auto": 0.70, "suggest": 0.50, "margin": 0.10 },
  "speakers": [
    { "track": "remote", "label": "Remote Speaker 1", "decision": "recognised", "person": "<uuid>",
      "score": 0.81, "runner_up": 0.42, "seconds": 54.2, "outcome": "confirmed" },
    { "track": "remote", "label": "Remote Speaker 2", "decision": "suggested",
      "candidates": [ { "person": "<uuid>", "score": 0.61 } ], "seconds": 31.0, "outcome": "corrected" },
    { "track": "local", "label": "Local Speaker 2", "decision": "skipped", "reason": "echo_voice" } ] }
```
`outcome` (`confirmed` / `corrected` / `ignored`) is stamped on Save: the record then tells a name the user
typed from one Parley proposed and the user accepted. Person ids resolve to names only through the store, so a
suggestion never writes someone's name into a meeting they may not have attended, and forgetting a person
empties it. Rows are found after a rename through `speaker_names`, as `EchoNotice` does.

### 4.6 Config keys (config.json; only the first has UI)
| Key | Default | Notes |
|---|---|---|
| `speaker_memory` | `"off"` | `"on"` / `"off"`; unknown reads as off (as `mic_echo_cancel`) |
| `speaker_memory_apply` | `"on_save"` | `"at_finish"` reserved for PR E; ignored before it |
| `speaker_memory_auto_threshold` | nil → calibrated | clamped: never below the calibrated value minus 0.05, never below suggest |
| `speaker_memory_suggest_threshold` | nil → calibrated | clamped to 0.30…auto |
| `speaker_memory_margin` | nil → 0.10 | |
| `speaker_memory_auto_min_recordings` | nil → 1 (or 2, §6) | |
| `speaker_memory_pending_days` | nil → 30 | days an unnamed print is kept; clamped to 1…365 |
`GoldenConfigTests` and `fixtures/resolved-config.golden.json` change with them.

### 4.7 Privacy rules for builders (add to AGENTS.md "Privacy and secrets")
A print exists only in the encrypted store and in process memory. Never in a transcript, `session.json`, a
`.diag` file, a log line, a notification, a fixture or a test snapshot. Logs: counts and tiers `.public`, scores
`.public` without a name beside them, names `.private`. No network code in any new file. With the setting off
the store is not opened and the embedder is not called.

### 4.9 Prints at pipeline time (owner decisions, 2026-12-17)
Why: measured on the owner's own calls (aggregates only, PR B), a print made afterwards from the raw archive
mic is the wrong audio where echo cancellation ran, and one mic row named as a far-end person was the mic
owner's own voice. So:

1. **New recordings.** `ChunkProcessor` embeds each chunk's speaker rows right after the echo check
   (`SpeakerPrintExtractor.embedChunk`): recipe 1's line rules on the chunk's own lines, echo lines and
   echo-verdict clusters left out, each row read from the file its diarizer just read — the system WAV, and the
   echo-cancelled copy of the mic when `mic_echo_cancel` is on (the raw mic WAV otherwise). At most 60 s per
   row and chunk, one `embed` call per row, no diarization pass. A stream whose pass gave no speaker vectors
   gives nothing: its chunk is not matched to the recording's speakers. The spans stay in memory
   (`SpeakerChunkPrints`, never Codable, never in `session.json`). Finalize pools them per speaker under the
   transcript's labels (its own speaker mapping; longest spans first until 60 s; under 10 s none), stamps
   `speaker_recognition.ref` and, once the transcript is written, keeps them in the store **unnamed**
   (`storePending`). Off, or with a diarizer that cannot embed: nothing is embedded, no store is opened.
   A crash loses the prints of the chunks already processed (recovery pools what it re-processes).
2. **Unnamed prints** live in the same sealed file (`pending`, each with its row's label), for
   `speaker_memory_pending_days` (30) and at most `maxPendingPrints` (2,000, oldest dropped). A Save
   (`replaceContribution`) moves a named row's print to its person; a later Save without the name gives it back
   unnamed, with its days starting again; forgetting a person drops their prints for good. A read never
   returns a print past its days; the file loses it at the next change, and at every launch
   (`VoiceprintStore.dropExpiredAtLaunch`: off the main actor, bounded at 10 s, deletion only). The launch
   sweep runs **whatever `speaker_memory` says**: an unnamed voice must not outlive its days because the
   feature was turned off. With no store file it does nothing at all — the file is asked for before the lock
   is taken, so no `voices` folder, no lock file and no Keychain read on a Mac that never used speaker memory;
   with one, it reads the file and its key, and writes only when a print has run out.
3. **One name on both sides.** When a name (compared as the store compares names) is on a mic row and a
   system row of one recording, the mic row gives no print: in the plan (`name_on_both_sides`), and in the
   store at Save (the naming still confirms the person; `Naming.track` says the side of a row without a print).
4. **Re-detect.** `TranscriptRediarizer` (given `speakerPrints`) makes the re-detected channel's prints again
   from the samples it decoded itself — re-cancelled where the recording was echo-cancelled; the kept
   analysis' own samples on a second run. The channel's old prints, named or not, are dropped from the store
   (`replacePrints(of:track:with: [])`) **before** the transcript is written with the new labels, and the
   fresh ones are filed after it: there is no moment with the new labels on disk and the old voices under
   them. The other channel is untouched. A transcript write that fails after the drop loses that channel's
   prints, nothing else.
   **Stale channels.** When the old prints cannot be dropped — `speaker_memory` is off (a re-detect then does
   not open the store), the diarizer cannot embed, or the store did not answer within its bound — the same
   transcript write adds the channel to `speaker_recognition.stale_tracks`, and nothing fresh is filed beside
   the old prints. Every reader of a recording's prints goes through
   `SpeakerRecognitionRecord.usablePrints(of:in:)`, which leaves out every print of a stale channel, so a
   voice is never read, shown or saved under a label the re-detect gave to another row. The mark is cleared
   by the next re-detect of that channel that drops the prints, or by the back-fill (below). Only a recording
   with a reference is marked: one without has no prints.
   **The record is merged at the write.** A re-detect reads the transcript minutes before it writes it. Under
   `TranscriptWrites`' lock it takes `speaker_recognition` as it is on disk then and applies only its own
   changes (`SpeakerRecognitionRecord.merged`): a back-fill stamp or a mark cleared meanwhile stays; a
   reference that appeared or changed meanwhile is kept — never replaced by a new one — its channel is marked
   stale (prints may sit under it with the old labels, not dropped) and nothing fresh is filed.
5. **Back-fill** (`SpeakerMemoryBackfill.run`): one pass the user starts, for recordings made before this.
   It lists the recordings, and for each transcript with a named row extracts the named rows' prints from the
   archive (the archive reader stays for this; recipe 1 with every exclusion above), saves them as a Save
   would, and stamps `speaker_recognition.backfill` `{at, recipe, rows}`. It asks its gate before every
   recording **and before every row** (never while Parley records or transcribes: the same signal as the
   library index's `LibraryIndexGating`), sees a cancel at the same points, and goes on where it was; a
   recording it was stopped in has nothing saved and no stamp. The extraction is bounded (300 s) and is
   cancelled, not left reading, when the bound passes. A recording whose prints the store already holds, or
   that a Save already recorded there (a confirmation or a rejection: the user's own record), is never read
   from its archive nor rewritten — asked once from a snapshot before reading, and **again under the store's
   lock at the write** (`replaceContributionIfUnrecorded`), so a Save made in the dialog while the recording
   was embedded is never replaced. Unnamed rows are not embedded. When the audio of any named row is gone,
   nothing is saved from the recording and nothing says it was done (`audioGone`), so a run after the audio
   is back does all of it. A recording whose transcript got a reference while it was read (a re-detect in the
   dialog) is left for the next run, with nothing filed (`changedMeanwhile`). A recording with
   `stale_tracks` has those channels' prints dropped, then the mark cleared, in that order (`staleCleared`);
   what was learned from such a channel is learned again when it is next re-detected with speaker memory on.
7. **Changes nobody waits for.** The pipeline's store changes (finalize, a re-detect, the back-fill, the
   launch sweep) are asked for behind `withCancellingDeadline`; the store does not write a change whose
   caller has stopped waiting. A Save, a rename and a forget are the user's and are never abandoned.
6. **`session.json`** keeps the diarizer's per-chunk cluster vectors it always had (same model as a print):
   keyed by chunk-local labels only, used only to match speakers across chunks, deleted at finalize; nothing
   builds or matches a print from them and no print is written there. A session that never finalizes keeps
   them until recovery finishes it.

**For C1/C2:** the dialog reads `SpeakerRecognitionRecord.usablePrints(of:in:)` (unnamed and named, never a
stale channel's; `store.prints(of:)` is internal to Core for that reason) instead of extracting; a Save passes each named row's
print and track in its `Naming`, and no print for a row of a stale channel; Settings → Voices gets the
back-fill's start/cancel and its counts, with the app's idle gate; a dialog Save of a row whose pipeline print
has expired can extract it from the archive itself (the back-fill leaves a recording a Save recorded alone);
the CLI `rename` does not name prints yet.

### 4.8 Calendar attendees (PR D, after the core)
At dialog time `CalendarService` looks up the event overlapping `metadata.recorded_at` (same picker rule, full
access only) and returns plain attendee names and e-mail addresses; Core's pure `AttendeeHints` then
(a) puts suggested people who are attendees first, (b) offers attendees with no print as "In the invite:" buttons
on unnamed rows, (c) remembers the e-mail on the person when such a button is used. It **never** changes a tier:
invites are often incomplete, so narrowing the gallery to them would trade wrong names for missed ones.
Attendee data is not written to the transcript or the log.

## 5. Failure modes

| Failure | Behaviour |
|---|---|
| Wrong person recognised | Visible before anything is written (on_save). "Not X" → hold; nothing was learned from it |
| Two voices in one cluster | consistency gate: not learned, suggest-only |
| One voice split in two rows | both suggested, neither recognised |
| Remote bleed on the mic channel | echo-verdict skip; remote-silent spans only; "not on both sides" rule |
| Own voice returned on the remote channel | Me is local-only; row skipped with a reason |
| Audio removed or missing | no check, no learning, one line saying so |
| Model revision or recipe changes | old prints inert, names kept, status line; never compared across models |
| Store unreadable / Keychain key gone | feature inert, Settings says so, file untouched |
| Recognition slower than 30 s | dialog continues; line "Known voices weren't checked (it took too long)." |
| A recording starts while the dialog embeds | the dialog's diarizer is its own instance, as for Re-detect today; the check is abandoned when the dialog closes |
| Same name, two people | treated as one person in 0.13.0; mismatches show up as rejections → hold (§8) |
| Save succeeded, learning failed | transcript is saved; one notification: "Parley couldn't save the voices you named. See Settings → Voices." |

## 6. Calibration on public audio only (PR B; the report is `docs/benchmarks/2026-12-speaker-memory-calibration.md`)

AMI is what the suite already uses (`scripts/fetch-diarization-fixtures.sh`, `PARLEY_REQUIRE_AMI_FIXTURE`,
`DiarizationRegressionTests`). Calibration is a **local, env-gated suite**, not a CI job:
`PARLEY_SPEAKER_CALIBRATION=<dir> bash scripts/swift-test.sh SpeakerMemoryCalibration`.

- **Fixtures.** `scripts/fetch-speaker-calibration-fixtures.sh` + a checked-in manifest (file, URL, SHA-256, meeting,
  channel, AMI global speaker id). Per-person close-talk files (`<meeting>.Headset-N.wav`), which are also the
  nearest public thing to Parley's mic channel (one main voice plus neighbours' bleed). Speaker ids come from the
  corpus's `meetings.xml`; the builder verifies every row and pins the SHA at first fetch. Git-ignored.
  - Genuine set: 4 scenario series whose four people are the same in every meeting (ES2004 is one), meetings
    `a` and `c` → 16 speakers with two sessions (32 files).
  - Impostor set: the `a` meeting of ≥ 9 more series → ≥ 52 distinct speakers in all.
- **Conditions** (each file rendered locally): `archive` (through `AudioArchiver`'s AAC, what the dialog really
  reads — the baseline), `narrow` (8 kHz band-limit then AAC, a call-codec proxy), `bleed` (another speaker mixed
  in at −12 dB). GPU and Neural Engine once on `archive`.
- **Prints** through the production `SpeakerPrintExtractor.extract`, spans from `VadSpeechMap` regions of the
  wearer (within 15 dB of the channel's loudest decile). One full-pipeline pass (ASR + diarization lines) on the
  genuine set confirms the shortcut gives the same scores within 0.02.
- **Trials.** Enrol on session `a` (60 s). Probe on session `c` at 10 / 20 / 40 / 60 s. Genuine: same global id.
  Impostor: every probe against every other speaker (≥ 2,650 per condition pair). All enrol × probe condition pairs.
- **Reported:** score histograms, EER, FAR/FRR in 0.05 steps per condition pair and probe length, mean-of-prints
  vs max-of-prints, one-session vs two-session enrolment, the consistency values of clean vs `bleed` prints.
- **Rules that set the constants (no judgement calls):**
  - `auto` = highest impostor score over every condition pair at ≥ 20 s, + 0.05, rounded up to 0.01.
  - If genuine rejections at `auto` exceed 50 % with one-session enrolment but not with two →
    `auto_min_recordings` = 2. If they exceed 50 % either way → 0.13.0 ships suggest-only, and the report says so.
  - `suggest` = the lowest threshold where a wrong person tops the list for ≤ 5 % of probes whose true speaker is
    absent from the gallery (open set, full gallery).
  - `consistency` = midpoint between the 5th percentile of clean prints and the 95th of two-voice (`bleed`) prints.
  - State the limit plainly: zero accepts in N impostor trials bounds the rate at about 3/N, not at zero.
- **In CI, with the fixture CI already fetches (no new download):** on `ES2004a.Mix-Headset.wav`, diarize, print
  each of the 4 clusters from its first half and its second half; every cluster's best match is itself and
  beats the best cross match by ≥ `margin`. This pins the plumbing, not the thresholds.

## 7. Tests (Swift Testing, `SwiftTests/TranscriberTests/`; new files are red at the merge base)

- `VoiceprintStoreTests`: sealed round trip; wrong key / tampered byte / newer schema → `unreadable`, file bytes
  unchanged; model mismatch → not compared, name kept; `replaceContribution` is idempotent and moves a print on a
  re-Save; caps; forget person; forget everyone removes file and key; 0600 and backup-exclusion set; failed
  write leaves the old file; name matching (case, diacritics, spaces).
- `SpeakerMatcherTests` (synthetic vectors): each §3 condition alone flips recognised → suggested; margin;
  one-to-one; two rows one person; Me local-only and `own_voice_on_remote`; cross-channel; hold; zero, NaN and
  wrong-dimension vectors → no decision; `calibration == nil` → never recognised.
- `SpeakerPrintExtractorTests` (fake embedder, built transcripts): flagged lines, echo-verdict labels and
  unattributed labels excluded; mic lines overlapping remote speech excluded; < 10 s; 60 s cap; consistency;
  missing audio; undiarized transcript.
- `SpeakerRecognizerTests`: record shape, ids not names, no array of 256 numbers anywhere in the file; written
  under the lock; re-detect drops one track's entries only; deadline → status; setting off → embedder and store
  call counts are 0 and the transcript is byte-identical.
- `SpeakerEnrolmentTests`: confirm, accept, correct, "Not X", pipeline label, echo row, Me flag moves, re-Save.
- `SpeakerMemoryNoticeTests`: every string of §2, singular/plural.
- `MeetingSummarizer` tests: the request body for a transcript with a record contains neither `speaker_recognition` nor a person id.
- `SpeakerMemoryAMITests` (§6, `.enabled(if:)` + `PARLEY_REQUIRE_AMI_FIXTURE` as `DiarizationRegressionTests`), `GoldenConfigTests`.
- Device test (PR C2 description, numbers only): opt in; name two people and Me in one real call; in the next
  call with them report tier, score and runner-up per row from the record; "Not X"; forget one; forget everyone.

## 8. Risks

1. **AMI is cleaner than a real call.** Mitigated by the `archive`/`narrow`/`bleed` conditions, the +0.05, and
   on_save. The `outcome` field then measures real use: wrong recognitions are countable from the owner's own
   transcripts, locally.
2. **Small genuine set** (16 speakers, 2 sessions): rejection rates are coarse. Enough to set a safe `auto`, not to promise a hit rate.
3. **FluidAudio 0.18.7 is next in the queue.** A changed diarizer revision or embedding file voids every saved
   print. Do the bump before 0.13.0 ships, or confirm it keeps `Repo.diarizer.revision` (question 3).
4. **Keychain.** A build signed differently may be refused the key → store unreadable. Dev builds should use a
   separate Keychain service suffix so `dev.py --debug-build` can never lock out the release store.
5. **`RenameDialog` is 868 lines of state** (#359, #341, #357). The new state must not disturb carry-over or the
   unsaved-names prompt; C2 gets the highest builder level and a manual pass over the #359 checklist.
6. **Memory.** The dialog may load a second diarizer manager (~0.9 GB idle) while a recording runs; same exposure as Re-detect today.
7. **Same name, two people; similar voices in one family or team.** Held to suggestions by rejections; a real fix (per-person disambiguation) is later work.
8. **Law.** Opt-in, local, deletable and disclosed is the product's part; telling the people recorded is the user's. Not legal advice; the copy says so in plain words.
9. The AMI mirror answered 503 to header-only requests while this was written; file sizes for the new fixtures are unverified (ES2004a's mix is 33 MB).

## 9. Docs to update
`CLAUDE.md` file map (8 files, changed entries); `AGENTS.md` privacy rule (§4.7); `ARCHITECTURE.md` (one
paragraph); `docs/pipeline.md` (new section after Re-detect, `speaker_recognition` in the metadata list, the data
directory file); `docs/parameters.md` (new "Speaker memory" table); `docs/gotchas.md` (append: `embedSpans` vectors
are raw; identity ignores compute units; Keychain service per build kind); `scripts/test-checklist.md`;
`README.md` (feature, test count); `ROADMAP.md`; `docs/benchmarks/` report; `.github/claude-review-prompt.md`
(one rubric line: prints never leave the store).

## 10. PR slicing

This week: A → (B ∥ C1) → C2. Four PRs ship the core. Reviewer is always a different model from the builder.

| PR | Goal | Files | Size (code / tests) | Builder | Reviewer | Order |
|---|---|---|---|---|---|---|
| **A** Store + matcher | Types, encrypted store, pure matcher, policy, config keys. No behaviour visible | `SpeakerMemoryTypes`, `VoiceprintStore`, `SpeakerMemoryPolicy`, `SpeakerMatcher`, `Config`, `ConfigManager`, `KeychainStore` (key facade), golden, `parameters.md`, AGENTS rule | ~650 / ~900 | **Opus, high** — multi-file, persistence and crypto must be exact | Fable, high | first; push the types file early so B and C1 can branch from it |
| **B** Prints + calibration | `SpeakerEmbedding` on FluidAudio, extractor, fetch script + manifest, calibration suite, AMI CI test, report; pins the constants in `SpeakerMemoryPolicy` | `FluidAudioDiarizer`, `SpeakerPrintExtractor`, `scripts/fetch-speaker-calibration-fixtures.sh`, tests, `docs/benchmarks/…` | ~500 / ~700 + report | **Opus, xhigh** — unfamiliar FluidAudio API, audio paths, a measurement that decides a safety threshold | Fable, max (the report and the constants are the design decision) | ∥ C1, after A's types |
| **C1** Recognise + learn (Core) | `SpeakerRecognizer`, `SpeakerEnrolment`, `SpeakerMemoryNotice`, the record, re-detect drop | those three, `TranscriptRediarizer`, `pipeline.md` | ~600 / ~900 | **Opus, high** — integration with the write lock, carry-over and echo findings | Fable, high | ∥ B, after A |
| **C2** Dialog + Settings | Consent sheet, card notes, "Not X", "This is me", background check, after re-detect, Voices section, device test | `RenameDialog`, `RenameWindowController`, `SettingsView`, `DesignSystem` if needed, checklist, README, CLAUDE.md | ~550 / ~150 (views are thin) | **Opus, xhigh** — messy, stateful view with three earlier features in it | Fable, high + owner device test | after C1 and B |

After the week (each its own PR):
- **D** Calendar attendee hints (§4.8) — Sonnet, high: a clear spec in two files. Reviewer Opus, medium.
- **E** `speaker_memory_apply: "at_finish"` — coordinator hook after the transcript is written, names applied
  through `TranscriptRenamer.applyRenames`, completion notice "Recognised by voice: Anna, Ben". Opus, high
  (the Stop path is delicate). Reviewer Fable, high. Only after question 1 is answered with real numbers.
- **F** #161 `SpeakerLabel` — design Fable, high; build Opus, high; adopts `SpeakerRow`.
- **G** Re-embed saved people after a model change, from their source recordings when the audio still exists — Opus, medium.

**For PR C, from PR B's review (2026-12-16):**
- C extracts prints on the rename dialog's own `FluidAudioDiarizer`, the one its re-detect uses, never on a
  second instance: a second instance is a second model stack (0.3 GB after an embedding, about 0.9 GB after a
  pass). On that one diarizer `embed` uses the manager already loaded, or loads one into the forced managers'
  slot, which the next re-detect releases before its own loads.
- B's "no second diarization pass" was measured on a stand-alone extractor over a finished transcript. C must
  check it again where it runs: opening the dialog, a re-detect and a Save must add no `process` / `prepare`
  call beyond the re-detect's own (count the "FluidAudio diarization starting" and "speaker analysis prepared"
  log lines), and the memory must be measured again with the dialog's `SpeakerAnalysisCache` held.
- B did not pin the calibration (§6): until the owner decides the two open gates in the report, C ships with
  suggestions only, and its tests must not assume a recognised name.

A single `/ci-review` in rounds per PR before `gh pr ready`; B's calibration numbers and C2's device numbers go in the PR descriptions.

## 11. Owner questions (with the recommended answer)

1. **May Parley write a recognised name into the transcript at the end of a recording, before you have looked?**
   Recommended: not in 0.13.0. Ship pre-fill + Save (one Return per meeting), which keeps every name
   user-confirmed and every learned print clean. Turn on `at_finish` (PR E) once your own recordings show no
   `corrected` outcome on a recognised row over a few weeks. The summary runs when the dialog closes, so a wrong
   unreviewed name would otherwise reach it.
2. **Encrypt the store with a Keychain key and leave it out of backups?** Recommended: yes to both. The cost:
   a Mac restored from Time Machine starts with no saved voices (names stay in the transcripts), and a lost key
   means naming people again. That is the right trade for biometric data that "stays on this Mac".
3. **FluidAudio 0.18.7 before or after?** Recommended: before 0.13.0 ships, or confirm first that it keeps the
   pinned diarizer revision. If the embedding model changes afterwards, every user names everyone once more.
