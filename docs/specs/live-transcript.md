# Live transcript during a call (preview only) and the per-Mac settings profile: build spec

Status: proposal, 2026-12-26. Covers #406. Read first: `AGENTS.md`, `CLAUDE.md`, `ARCHITECTURE.md` (Capture,
The pipeline, The record), `docs/pipeline.md`, `ChunkRotator.swift`, `WavFileWriter.swift`, `ChunkSession.swift`,
`ModelResidency.swift`, `ModelFit.swift` (`MachineProfile`), `MCPTools.swift`.

Owner decisions this spec needs are marked **OWNER:**. Section 11 lists them all.

## 1. Summary

- **The live transcript is a preview.** The record stays the offline chunked pass (chunk closes, then ASR,
  diarization, VAD, echo dedup on the whole chunk). The preview never feeds the record, never replaces it,
  never changes it, and is deleted once the transcript exists.
- **Off by default on every Mac** (owner decision). The user turns it on with one toggle. The Mac's profile
  then picks the tier this Mac can afford. The user never tunes the engine.
- **Two tiers.** Both were approved by the owner. The rolling re-run was dropped (section 3).
  - **Finished parts** (tier 1, step 1 of #406): the chunks already processed for the recording in progress,
    shown in the Meetings window and served to agents. No extra model, no extra CPU. Lag: one chunk plus its
    processing, up to ~32 min at 30-min chunks.
  - **Streaming** (tier 2, step 2 of #406): words within 13 s. It runs FluidAudio's sliding-window
    Parakeet TDT v3, the model Parley already loads, on both streams. Lines are labelled "You" / "Them", with no
    live diarization.
- **No change to the capture path.** The preview reads the WAV files the helper is already writing, from the
  app, off the main actor. Nothing new is put on the capture callback, the capture queue or XPC.
- **Airgap unchanged.** The preview leaves the Mac only through the existing, logged and stamped MCP read
  path, with `live: true` on every answer.

## 2. Goals and non-goals

Goals

1. The user can see what was said during the call, in the Meetings window, without waiting for the stop.
2. An agent the user has allowed (`agent_access: read`) can read what was said so far through the MCP server.
   The answer is marked as a draft.
3. The record's quality does not change at all. The final transcript is byte-for-byte what it would have been
   with the preview off (section 9, test T1).
4. Parley stays always-on friendly. The preview costs nothing while idle. On the 8 GB M1 Air it costs nothing
   unless the profile allows streaming there.
5. Per-Mac defaults, so nobody tunes `chunk_duration_minutes` or `diarization_compute_units` by hand.

Non-goals

- Live captions as the record, or any path that writes preview text into the transcript, `session.json`, the
  summary, the library index or the voice-print store.
- Live diarization. Sortformer streaming was rejected for quality and stays rejected
  (#406). The preview says "You" and "Them" only.
- Live summaries, live action items, or a live search index.
- Translation, or a floating caption window over the call app. That could come later, as its own spec.
- Changing how chunks rotate, the chunk length's minimum (10 min), or anything the helper does.

## 3. The three options (from the #406 discussion) and what was decided

| # | Option | Decision |
|---|---|---|
| 1 | Finished parts: expose processed chunks during the call | **Approved**: tier 1 |
| 2 | Rolling re-run of the offline model on the last few minutes | **Dropped**: it holds the full model for the whole call, adds bursts of CPU, lags by minutes, and tier 2 does better |
| 3 | Streaming ASR on both streams, "You" / "Them" | **Approved**: tier 2 |

**OWNER:** the brief said "options 1 and 3 are OK, option 2 dropped". This spec reads them as the rows above,
which match #406's "Step 1", "Dropped" and "Step 2". Confirm. If "options" meant the per-Mac settings list instead, sections
6 and 8 change.

## 4. What the user sees

### 4.1 Settings → Transcription

```
Live transcript                                              [ off ]
  Shows what is being said while you record. A draft: the transcript written when the
  recording finishes is the record, and the draft is deleted then.
  On this Mac: finished parts every 30 minutes.        (8 GB Mac)
  On this Mac: words within 13 seconds.                (more than 8 GB)
```

- One toggle (`live_transcript`, default `off`). The line beneath it says which tier this Mac's profile picks
  and why, in words, never a model name.
- When the profile gives this Mac the streaming tier, there is an "Only finished parts" override, which is
  `live_transcript_tier: finished_parts` (M3).
  **OWNER:** may an 8 GB Mac override up to streaming? Proposed: no until the M1 Air measurement (section 9, M-1).

### 4.2 The Meetings window

The "recording in progress" row in `LibraryView` (it exists today) opens a detail pane with:

- A header: "**Draft — live preview.** The transcript is written when the recording finishes and replaces this."
  The word "Draft" is in the header and on every line group. It is not a tooltip.
- Tier 1: the finished parts as turns, under pipeline labels ("Speaker 1"). Those labels may change at the stop.
  The line under them reads "Up to 14:32 · the next part at about 15:02".
- Tier 2: the finished parts, then the streamed tail below a divider ("Since 14:32, live"), as "You" / "Them"
  lines in a lighter colour. A volatile hypothesis is not shown. Only text the engine has confirmed is shown, so
  lines do not rewrite themselves while the user reads them.
- No Play, Rename, Summarize or Re-detect on a draft. Copy is allowed (an explicit click, as for a finished
  meeting), and the copied text starts with "Draft (live preview), not the record:".
- When paused (section 7): "Live preview paused: the Mac is hot" / "…Low Power Mode" / "…memory is low". Finished
  parts keep coming.
- At the stop the pane shows "Finishing…". When the transcript exists, the row becomes the normal meeting and the
  draft is gone.

### 4.3 The menu panel and the island

There is nothing new on the menu panel or the island. The island must never take focus (#118), and a caption
strip there would invite the user to treat the draft as the record.
**OWNER:** do you want a one-line "last thing said" in the menu panel? Proposed: no, in this spec.

### 4.4 Agents (MCP)

**OWNER:** serving live items to agents widens what the user agreed to when they turned on Agents
(`AgentAccessSetup`'s consent copy speaks of their meetings, not of a call still going on). The choices:
(a) no live items for agents; (b) yes, under the existing `agent_access: read`; (c) its own switch
(`agent_access_live`, off by default) with consent copy that says calls in progress are readable. **Proposed:
(a) until (c) exists.** Everything below in this section applies only once the owner picks (b) or (c).

- `list_meetings` and `search_meetings` show the recording in progress as one item with `"live": true` and
  `"draft_until": "<when the transcript is written>"` (null while recording). `index.recording_in_progress_since`
  stays as it is today.
- `get_transcript` on that item's id returns the draft lines, fenced like every body. The first fenced line is
  `DRAFT — live preview, not the record. Speakers are provisional.` Every line carries `live` and its tier.
  Tier 2 lines read `[~00:12:34] Them (live): text`. The `~` marks a time that is approximate to about a second.
- `search_meetings` matches draft lines with the same grammar (`LibrarySearchQuery`), by a bounded in-memory scan
  of the draft file's lines, not FTS: the draft is never indexed. Its hits are in their own `live_hits` array,
  never mixed into a finished meeting's hits.
- `get_summary` on a live item answers "no summary until the recording finishes".
- Every read is logged before it is answered, as today (`AgentAccessLog`, kind `transcript` / `excerpt`, the live
  item's id). The stamper folds it into the transcript once that exists (section 8.3).
- Polling cost: each answered read appends one log line with `F_FULLFSYNC`. An agent polling a live item every
  few seconds would turn that into a steady stream of full flushes during the call. M-1 measures it at one read
  every 5 s; until then the server answers a live item at most once per 5 s per client, and a read within that
  window gets the previous answer's `as_of` and "unchanged" (still logged as a metadata read).

## 5. How audio reaches the preview (real-time constraints)

The rules from `AGENTS.md` hold. Nothing on an audio callback or capture queue blocks, allocates, locks, logs or
awaits per buffer, and the main thread never waits on a device or XPC. The preview therefore adds nothing to the
helper.

**Design: the app tails the chunk WAVs the helper is already writing.**

- `WavFileWriter` appends PCM with each callback and rewrites the 44-byte header plus `fsync` every 0.5 s
  (`syncInterval`). The bytes are in the file, and readable by another process through the page cache, as soon as
  `write` returns.
- The app knows the current chunk's two paths. `ChunkRotator` names them (`<base>-<index>.wav`,
  `<base>-<index>_mic.wav`) and emits `FinalizedChunk` at each rotation.
- A new `LiveAudioTailer` (TranscriberCore, behind a `LiveAudioSource` seam) runs on its own serial queue,
  outside the cooperative pool. About every 500 ms it does the following:
  - It `stat`s each file and reads from its last offset to the size, rounded down to whole frames. It reads the
    header's rate and channel count, and never trusts the header's data size.
  - It converts to 16 kHz mono Float32 a block at a time (`Mono16kReader`'s resampler, kept across blocks).
  - It hands each block to the stream's engine.
  - Each read is at most 1 s of audio (48 kHz × 2 bytes ≈ 96 KB per track), with no per-buffer log line, and
    every read is bounded by `FolderReads`. The recordings folder's volume can be a hung share.
- **Rotation**: on `FinalizedChunk(n)` the tailer reads file *n* to its end, then moves to *n + 1*. A mid-chunk
  format change can make the helper rotate its writer to a segment file (#94, `SegmentNaming`). The tailer follows
  the naming `SegmentDiscovery` already knows. It never guesses: a file it cannot place is a gap in the preview,
  and the preview shows it as "…".
- **Crash, XPC restart, sleep**: the tailer stops when `AppState.phase` leaves `.recording` and on
  `captureWillStart`'s restart path, then starts again from the current files' ends. A gap in the preview is
  acceptable. The record's gaps are handled by the capture-reliability machinery, as today.
- **Disk I/O**: about 192 KB/s of reads of pages that are almost always still cached, against the helper's
  192 KB/s of writes. The tailer never opens a file for writing, never truncates, and never takes
  `TranscriptWrites`.

Rejected alternatives:

- **The helper pushes audio over XPC.** It would put a copy and an XPC send on, or next to, the capture queue.
  It would also double the protocol's surface, and the helper is the part that must not change.
- **A shared-memory ring between the helper and the app.** It is real-time safe if done right. But it changes the
  helper, adds a new failure mode next to capture, and saves only about 0.5 s of latency against a 13 s preview.
  Worth revisiting only if tier 2's latency target drops under 2 s.
- **The app opens its own `AVCaptureSession` or tap.** That would be a second capture of the same devices. It
  goes against the dual-stream design, and it doubles the permission and alarm surface.

## 6. Engine choice (tier 2)

### 6.1 What the pinned FluidAudio (0.18.7, `a4a2679`) offers

From the sources at that commit (`Sources/FluidAudio/ASR/Parakeet/{Streaming,SlidingWindow}`) and its
`Documentation/Benchmarks.md`. The WER figures are LibriSpeech test-clean (read English), not meeting audio.

| Option | API | Languages | Extra model resident | Latency | Published cost |
|---|---|---|---|---|---|
| **A. Sliding-window Parakeet TDT v3** | `SlidingWindowAsrManager`, `loadModels(_ models: AsrModels)`, `streamAudio`, `tokenUpdates` | the 25 European languages Parley already transcribes | **none if it shares the loaded `AsrModels`** | `chunkSeconds + rightContextSeconds`: 13 s with `.default` (2 + 11 + 2 s window, fits the model's 15 s input) | each 15 s window is encoded once per 11 s of audio, 1.36× the audio. At TDT v3's published 110× RTFx (FluidAudio's batch benchmark, M5 Pro), an **estimate** of ~1.2 % of real time per stream; M-1 measures it |
| B. Parakeet EOU 120M | `StreamingEouAsrManager`, `StreamingChunkSize` 160/320/1280 ms | English | 120M params, a second download | 0.32 s at 320 ms | 4.88 % WER, 19.3× RTFx at 320 ms (M2) |
| C. Nemotron Speech Streaming 0.6B (English) | `StreamingNemotronAsrManager`, 560/1120/2240 ms | English | 0.6B, second download | 2.24 s default | 2.64 % WER, 87.4× RTFx at 2240 ms |
| D. Nemotron multilingual 0.6B | `StreamingNemotronMultilingualAsrManager` | ~40 | 0.6B | 0.56–2.24 s | **no published model**: local conversion only (Linux + CUDA). Not usable |
| E. Parakeet Unified 0.6B | `StreamingModelVariant.parakeetUnified*` | English | 0.6B, second download | 0.32–2.08 s | 2.21 % WER, 29.1× RTFx overall streaming (M5 Pro) |

### 6.2 Recommendation: option A

- **No second model and no new download.** The preview shares the `AsrModels` that `FluidAudioEngine` already
  loads (`SlidingWindowAsrManager.loadModels(_ models:)` takes them). Section 8.5's airgap rule holds trivially:
  models download only in Setup or on a Settings Save.
- **Multilingual**, like the record. B, C and E are English only. A Parley user on a French or German call would
  get either nothing or the wrong script (FluidAudio's own note on #512 says streaming windows are more prone to
  wrong-script tokens; `SlidingWindowAsrConfig.language` filters them). Pass the language the record uses when
  there is one.
- **Cheapest on compute.** The audio is encoded 1.36 times; at the published 110× RTFx that is an **estimated**
  2.5 % of the Neural Engine for both streams, in one burst per 11 s. M-1 measures the real share. B costs a continuous model at 19× RTFx.
- **Its cost is latency** (13 s), and the preview does not need words in under a second. If the owner wants
  them faster, `chunkSeconds` 6 s (2 + 6 + 2) gives 8 s at 1.7× encode. That is a constant, not a key.
- **What it costs in memory**: the ASR stays loaded for the whole call. Today it is released between chunks
  (#400, `ModelReleaseReason.pipelineIdle`). With the preview on, the preview holds a `ModelResidency` pass from
  the first block to the stop. The ASR's own footprint (mostly clean mapped model files, reclaimable) then stays
  resident between chunks. **Not measured yet**: M-2 in section 9.
- **To verify in the M3 spike, before anything ships:**
  - Two `AsrManager`s share one `AsrModels`: the offline pass and the preview, concurrently at a chunk boundary.
    Check that this is safe with Core ML (it shares `MLModel` instances), and that the offline pass's words are
    byte-identical with the preview running (T1).
  - If it is not safe, the preview **pauses while a chunk is processed** (about 30–60 s every 30 min) and never
    loads a second copy. `ModelResidency` already forbids a second copy beside a released one.

**OWNER:** option A (multilingual, 13 s, no new model), or B/C for English only at under 3 s with a second model
and a download? Proposed: A. B and C stay behind the seam (`LivePreviewEngine`), for if a measurement says A
falls short.

### 6.3 Echo on the preview

On loudspeakers the mic hears the far end, so "You" would repeat "Them". The record handles this per chunk
(`EchoDeduplicator`, `mic_echo_cancel`). The preview handles it with text only, and changes nothing in the record:
a confirmed mic line whose words match a system line within ±2 s (≥ 70 % word overlap, `EchoTextNormalizer`) is
not shown. A false hide costs one draft line. The record still has it.

## 7. Failure modes and when the preview stops

The preview is the first thing to stop. Capture and the offline pass are never slowed to keep it running.

| Condition | Tier 1 (finished parts) | Tier 2 (streaming) |
|---|---|---|
| `live_transcript` off | nothing | nothing |
| Recording, all nominal | shown | shown |
| Thermal `.serious` / `.critical` (`ProcessInfo.thermalState`) | shown | **paused**, resumes at `.fair` or better (after the minimum pause) |
| Low Power Mode | shown | **paused** |
| Memory pressure (the `DispatchSource` warning `ResidentModels` already watches) | shown | **paused**: releases its residency pass, so the ASR can be released |
| Stopped, transcript not written yet (finishing) | shown | stopped: no new words |
| Transcript written | draft deleted | draft deleted |
| Engine throws, or a window fails | shown | one notice ("Live preview stopped: it could not keep up"), no retry for this recording. Never an alarm: the record is unaffected |
| Tailer cannot read a file, or the folder hangs | shown | a gap ("…"), then the next file |
| Preview falls behind real time by > 60 s | shown | drops to the newest audio and shows "…". It never queues unbounded audio |
| App crash during the call | the draft file is swept at the next launch once no session is in flight, or once the recovery's transcript exists | same |

The decision is pure: `LiveTranscriptPolicy.decide` (M1, landed with this spec). Its precedence is memory
pressure, then thermal, then Low Power Mode, because memory is what can hurt the record.

**Minimum pause (hysteresis).** A paused stream resumes only after every pause condition has been clear for
60 s on a monotonic clock (`LiveTranscriptPauseHold.minimumPause`, M1). A condition that returns within those
60 s restarts the wait. This stops a thermal state hovering at the `.serious` edge, or a burst of
memory-pressure warnings, from loading and dropping the residency pass every few seconds. The app feeds every
decision through the hold (`LiveTranscriptPauseHold.apply`); `off` and `finishedParts` clear it.

## 8. Design details

### 8.1 Where draft text lives

- **Tier 1** reads `session.json`'s `ProcessedChunk` segments and reconciles speakers across the chunks done so
  far in-process, exactly as the finalize does: `SpeakerReconciler`'s mapping from the per-chunk speaker vectors,
  then `TranscriptMerger.merge`. `AGENTS.md` allows those vectors for exactly this, cross-chunk matching under
  chunk-local labels. They stay in the app's memory for the merge and are dropped after it: **no vector ever
  reaches the draft file**, the Meetings window or the MCP server (T5 checks the file). Nothing builds or matches a
  voice print from them. The labels are the ones the finalize would give at that point. Lines flagged
  `filtered`, `echo` or `duplicate` are hidden, as in the record.
- **One draft file for both readers**:
  - Path: `<Application Support>/Parley/live/<session-id>.json`, mode 0600 in a 0700 folder, excluded from
    backup, atomic temp + rename.
  - The app writes it after each processed chunk (tier 1) and every 5 s of confirmed words (tier 2).
  - The Meetings window reads the app's memory. The MCP process reads this file (bounded, read-only).
  - It is in Application Support, never the recordings folder. That folder may be a share or synced, and the
    library indexer must never see a draft (`LibraryReconcile` would list it as skipped).
  - It holds only lines, times, labels, tier and the session's start. There are no vectors and no audio paths.
  - It is deleted when the transcript is written (`TranscriptionRunner.finalize`'s success path), on a discard,
    and at launch for any session not in flight.
  - **OWNER:** is a draft file on disk acceptable? It is plaintext of the meeting, as `session.json` already is.
    The alternative is no MCP access to tier 2 (the MCP process cannot read the app's memory). Proposed: yes.
- The draft is never indexed (`LibraryIndexKeeper` stays closed while recording, as today), never summarized,
  and never used by `SpeakerChunkPrints` or the matcher.

### 8.2 The record is untouched

- The tailer opens WAVs read-only. Tier 2 never writes to `session.json`, a chunk, the archive or the transcript.
- The offline pass does not know the preview exists. Nothing in `ChunkProcessor`, `TranscriptionRunner` or
  `StreamLabeling` reads draft text. A source-scan test (T2) keeps it so: no file under the pipeline may reference
  `LiveTranscript*` types except `LiveTranscriptPolicy`.

### 8.3 The access log and the disclosure stamp

- Draft reads are logged with the live item's `MeetingKey` (day + `HHMMSS[-name]` of the session).
- The recording may be renamed at the stop (#358). `AgentAccessStamp.locate` already falls back to
  `MeetingKey.resolve` by day and start time, so the stamp lands on the final transcript under its new name.
- **A recording that never gets a transcript** (discarded, or a crash that recovery cannot finish): the access
  log line is the record of that read, and nothing else is. The terminal state is defined so it does not stay
  owed for ever:
  - A session **known discarded** (the user discarded it, or recovery finished it with no transcript: a
    `SalvageOutcome` that wrote none) is marked in the stamper's state as `no_transcript` with the time. Its
    reads stop counting in `AgentAccessSetup.owed`, and Settings → Agents shows "read while recording, then not
    kept" for it from the log.
  - A session whose fate is unknown (no transcript, no discard known, the recovery not run yet) stays owed, as
    today, until recovery decides it.
  - T6 covers both.
- **OWNER:** should the transcript also say "read by an agent while recording" (`agent_access.kinds` +
  `live_transcript`)? Proposed: yes, as a new kind value. `TranscriptDisclosure.merged` keeps unknown kinds.

### 8.4 The per-Mac settings profile

**Which settings are profiled:**

| Setting | Key | Why per Mac |
|---|---|---|
| Live transcript tier | (derived) `live_transcript_tier` override | 8 GB vs more |
| Diarizer compute units | `diarization_compute_units` | GPU ~1.41 GB vs Neural Engine ~0.88 GB peak per 30-min chunk, same speakers on the files measured |
| Chunk length | `chunk_duration_minutes` | shorter means a lower peak, at a speaker-matching cost (15 vs 30 min unmeasured) |
| Model release at rest | none: on everywhere since #400 | listed in #406, **not profiled**: there is no Mac on which keeping models hurts less than releasing them |

Candidates later, in the same struct: the thermal thresholds above, and the re-detect memory bound.

**How a Mac is identified:**

- The profile is **derived on every launch, never stored**, from `MachineProfile` (RAM, OS, Apple Intelligence)
  plus `hw.model` (e.g. `Mac14,2`) and the chip family (`machdep.cpu.brand_string`, e.g. "Apple M1"). There is no
  serial, `IOPlatformUUID` or any persistent hardware id: nothing new to protect, and nothing leaves the Mac anyway.
- `config.json` stores only the user's **overrides**, with a fingerprint of the Mac they were made on:
  `"profile_overrides": {"machine": "Mac14,2/8GB", "keys": ["diarization_compute_units"]}`.
- A key in `keys` is the user's choice. Any other profiled key follows the profile, even when config.json holds a
  value. Every config Settings ever saved holds every key, so a value alone cannot say who chose it.
- **Migration Assistant** carries config.json to a new Mac. On a fingerprint mismatch, the overrides are dropped
  and Settings says once: "Settings tuned for your previous Mac were reset to this Mac's defaults."
  **OWNER:** drop the overrides on a new Mac (proposed), or keep them?
- **Upgrade of existing installs**: no `profile_overrides` key means nothing was overridden. An install whose
  config.json says `diarization_compute_units: "neural_engine"` was set by hand (it has no UI) and becomes an
  override. Values equal to the old defaults (`all`, `30`) follow the profile.

**Defaults per RAM class** (`MachineClass`, from `ProcessInfo.physicalMemory`):

| Class | RAM | Live tier when on | `diarization_compute_units` | `chunk_duration_minutes` |
|---|---|---|---|---|
| `constrained` | ≤ 8 GB | finished parts | `all` until measured (candidate: `neural_engine`) | 30 |
| `standard` | ≤ 16 GB | streaming | `all` until measured (candidate: `neural_engine`) | 30 |
| `roomy` | > 16 GB | streaming | `all` | 30 |

The diarizer figures today are from the M5 Pro only. With the current `segmentation.batchSize` of 8
(`docs/parameters.md`), one diarization peaks at GPU 755 MB vs Neural Engine 362 MB on a 30-min file, and GPU
708 MB vs Neural Engine 306 MB on AMI ES2004a (17.5 min), time within noise. The whole-pipeline figures quoted
for `diarization_compute_units` (1.41 vs 0.88 GB) were measured at batch size 32. None of it was measured on a
≤ 16 GB Mac or on an M1's older Neural Engine. **Existing installs keep `all`**; the profile moves a class to
`neural_engine` only after it is measured on a Mac of that class (the M1 Air test, or another ≤ 16 GB Mac).

- **OWNER:** who measures the diarizer on a Mac with 16 GB or less, and when? Until then every Mac stays on
  `all`. Proposed: keep `all`, and switch a class only after that measurement.
- **OWNER:** the chunk length stays 30 everywhere until the 15-vs-30 measurement (M-3).
- The chip does not enter the defaults yet (only RAM does). It is in the fingerprint so a later rule can use it
  without a migration.

### 8.5 Airgap

- No new network code. The tier 2 engine is the already-downloaded TDT v3, used with FluidAudio offline
  (`FluidAudioRuntime`, #351). The source-scan test that already guards the pipeline gains `LiveTranscript*.swift`.
- The draft leaves the Mac only through the MCP read path: logged before it is answered, stamped into the
  transcript, `live: true`.
- The draft is never written as the record, never summarized, and never sent to the summary endpoint.

## 9. Test plan

Unit (Swift Testing, `SwiftTests/TranscriberTests/`, fakes only):

- **T1 Record untouched.** The same synthetic two-stream recording (`say`) through the chunked pipeline, with the
  preview off and on (fake engine, real tailer), and no agent read: the transcript JSON is byte-for-byte
  identical. (An agent's read changes `metadata.disclosure` by design; that is T6's.)
- **T2 Source scan.** Pipeline files reference no `LiveTranscript*` type other than the policy. Live files contain
  no network symbols.
- **T3 Policy.** The rows of section 7's table the policy decides (mode, activity, tier, the three pauses),
  the precedence, the minimum pause (held for 60 s after the last condition clears; a condition that returns
  restarts the wait; `off` and `finishedParts` clear it), the RAM-class edges (8 GiB exactly,
  8 GiB + 1 byte, 16 GiB, 0), decode tolerance (`"on"`, `"ON"`, `1`, `null`, an object). Landed in M1.
- **T4 Tailer.** Against a `WavFileWriter` written by the test:
  - reads only whole frames, and never past the size;
  - follows a rotation and a segment file;
  - turns an unreadable file into a gap;
  - a file shorter than its last offset (replaced) starts again at 44;
  - bounded reads on a fake hung folder.
- **T5 Draft file.** 0600 in a 0700 folder, no speaker vector or any number-array field (a scan of the written
  file), deleted on finalize, discard and the launch sweep. Never
  under the recordings folder.
- **T6 MCP.** A live item in `list` and `search` with `live: true`, the fenced DRAFT line, `get_summary`'s answer,
  the log line written before the answer, no answer when the log fails, the stamp landing on the renamed
  transcript, a read inside the 5 s window answered "unchanged", the transcript's `metadata.disclosure` gaining
  the live read, and the two terminal states of §8.3: a session known discarded stops counting in `owed`, one of
  unknown fate keeps counting. With live items off for agents (§4.4 (a)), no live item in any answer.
- **T7 Echo filter.** A mic line matching a system line ±2 s is hidden from the draft only.
- **T8 Profile.** Fingerprint match and mismatch, an upgrade with explicit old defaults, an override kept.

Device (owner's Mac, release build, real call; the numbers go in the PR):

- **M-1**: peak and average physical footprint, the Neural Engine share of tier 2 (estimated at 2.5 % in §6.2),
  the cost of an agent reading a live item every 5 s (log `F_FULLFSYNC` writes per minute, and their I/O beside
  the helper's WAV writes), (`/usr/bin/time -l` / `vmmap --summary`, not RSS), and CPU / ANE
  load (`powermetrics`), for a 1-hour call: (a) preview off, (b) tier 1, (c) tier 2.
  - Target: (b) = (a) within noise.
  - Target: (c) at most +150 MB average over (a), and no new peak over (a)'s chunk peak.
  - The owner has no M1 Air, so the 8 GB decision is made from these numbers plus the rule that 8 GB gets
    tier 1 only.
- **M-2**: the ASR's resident footprint held between chunks (the cost of option A's residency).
- **M-3**: chunk length 15 vs 30 × GPU vs Neural Engine. Peak memory and speaker errors against a hand-checked
  recording from the owner's local corpus (never committed).
- **M-4**: tier 2 on a loudspeaker call. How many "You" lines are echo after the text filter.
- **M-5**: the transcript is identical with the preview on and off for the same audio (the CLI's single-file path
  on a recorded pair, T1 on a real file).

## 10. Milestones

| M | Content | Capture path | Ships to users |
|---|---|---|---|
| **M1** (this branch) | `live_transcript` key (default off, decode-tolerant), `MachineClass`, `SettingsProfile` (live tier only), `LiveTranscriptPolicy.decide`, `LiveTranscriptPauseHold` + tests. Nothing reads them yet | untouched | no |
| M2 | Tier 1: draft built from `session.json` after each chunk (`SpeakerReconciler` + `TranscriptMerger`, as the finalize), the draft file, the Meetings window's in-progress pane, the launch sweep; the MCP live item, the log and the stamp only after OWNER q10 | untouched | yes, behind the toggle |
| M3 | Tier 2 spike: `LiveAudioTailer`, option A sharing `AsrModels`, T1 under concurrency, M-1/M-2 measured. Go or no-go | untouched | no |
| M4 | Tier 2: "You" / "Them" tail, echo text filter, pauses, Settings toggle and tier line | untouched | yes, on the profile's classes |
| M5 | Per-Mac profile for `diarization_compute_units` and `chunk_duration_minutes`, `profile_overrides`, the migration notice | untouched | yes, after M-3 |

## 11. OWNER questions

1. Section 3: are options 1 / 2 / 3 the finished parts / rolling re-run / streaming (as read here)?
2. Section 6.2: engine option A (multilingual, 13 s, no new model), or English-only B/C (< 3 s, second model and
   download)?
3. Section 4.1: may an 8 GB Mac override up to streaming before the measurement? Proposed: no.
4. Section 8.1: is a draft file in Application Support acceptable, so agents can read tier 2? Proposed: yes.
5. Section 8.3: stamp "read by an agent while recording" as its own kind? Proposed: yes.
6. Section 8.4: on a new Mac (migration), drop the overrides? Proposed: yes, with a one-time notice.
7. Section 8.4: who measures the diarizer on a Mac with 16 GB or less, and when? Until then every Mac keeps
   `all`. Proposed: keep `all`, switch a class only after that measurement.
8. Section 8.4: chunk length stays 30 min everywhere until M-3? Proposed: yes.
9. Section 4.3: no "last thing said" line in the menu panel? Proposed: none.
10. Section 4.4: serve live items to agents: (a) no, (b) yes under `agent_access: read`, or (c) its own switch
    with consent copy that names calls in progress? Proposed: (a) until (c) exists.
