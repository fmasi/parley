# Tunable Parameters

All parameters are set in `~/Library/Application Support/Parley/config.json` using `snake_case` keys. Parameters not present use defaults.

---

## Recording

| Parameter | Config Key | Default | Description |
|-----------|-----------|---------|-------------|
| Recording directory | `recording_directory` | `~/Documents/Recordings` | Directory where session WAV files and transcripts are written. |
| System audio source | `system_audio_source` | `"core_audio_tap"` | Which mechanism captures system (remote) audio. `"core_audio_tap"` = Core Audio output process tap (#103), the default for new installs: a strict superset that also captures Continuity/iPhone and VoIP call audio ScreenCaptureKit misses; prompts for System Audio Recording permission on first use and applies to the next recording. `"sck"` = ScreenCaptureKit (legacy, until #221). An existing `config.json` without this key keeps decoding as `"sck"`: it was written by an SCK-era build (spec §11.1). |
| Chunk duration | `chunk_duration_minutes` | `30` | How many minutes of audio per rotating chunk. Enforced minimum of 10 minutes (`validatedChunkDuration`). |
| Silence detection enabled | `silence_detection_enabled` | `true` | When `true`, recording auto-stops after the silence timeout elapses without speech. |
| Silence timeout | `silence_timeout_minutes` | `5` | Minutes of silence before auto-stop (requires `silence_detection_enabled`). |
| Last microphone device ID | `last_microphone_device_id` | `null` | `AVCaptureDevice` unique ID of the microphone last selected in the session dialog. Restored automatically on next launch. |
| Recent microphone device IDs | `recent_microphone_device_ids` | `null` | Written by the app: the inputs the user chose by hand (a start or a switch on a specific mic), newest first, at most 3. If the mic must follow away from a removed input while the lid is closed, it moves to the most recent one present instead of the silent built-in mic (#315). |
| Calendar lookahead | `calendar_lookahead_minutes` | `10` | Minutes ahead of now within which a scheduled meeting counts as the current one when the session name is taken from the calendar (recording started just before the meeting). `0` = only a meeting already under way. |

---

## Engine

| Parameter | Config Key | Default | Description |
|-----------|-----------|---------|-------------|
| Transcription engine | `engine` | `"fluid_audio"` | Which ASR engine to use. Values: `"fluid_audio"` (Parakeet, ~500 MB download, 25 EU languages; the default), `"speech_analyzer"` (Apple, macOS 26+, no download; labelled "not yet usable" because it produces blank transcripts on the live chunk path until #223). A config without the key, or with an unknown value, follows the current default (`.resolvedDefault`). The chosen engine must pass a one-second preflight at Setup Continue and Settings Save (`EnginePreflight`). One exception at Save: an engine whose model is not downloaded yet has nothing to preflight, so it is saved and the Save starts its download (`EnginePreflight.saveStep`). |
| Output format | `output_format` | `"txt"` | Transcript file format. Values: `"txt"`, `"json"`, `"srt"`. |
| VAD speech threshold | `vad_speech_threshold` | `0.5` | Minimum VAD probability (0–1) to classify a frame as speech. Higher values are stricter and discard more uncertain frames. Applies to `VadSpeechMap` quality filtering in speaker assignment. |

Fixed, not configurable via `config.json` (set in `FluidAudioEngine.makeAsrConfig`, snapshotted by `GoldenConfigTests`): FluidAudio's `ASRConfig` defaults, with the two long-form seam values named in `seamOverrides` (gotcha 103).

| Setting | Value | Why |
|---------|-------|-----|
| `resamplerQuality` | `.balanced` (FluidAudio's default since 0.18.4) | The resampler that brings Parley's 48 kHz chunks to the model's 16 kHz for ASR. Up to FluidAudio 0.18.3 a file over 30 s went through `.fast` (aliasing above 6 kHz) and a shorter one through `.best`'s equivalent. AMI ES2004a at 48 kHz, 2026-12-16, an M5 Pro shared with other builds (times under load): `.fast` WER 15.64%, 14.6–15.0 s; `.balanced` 15.37%, 22.8–23.0 s; `.best` 15.33%. Kept for accuracy, at about 8 s more per 17.5 min of audio. `.fast` here takes ASR back to the old resampler, NOT the diarizer: `OfflineDiarizerManager.process(url)` resamples at `.balanced` with no switch (gotcha 108). |

---

## Echo Deduplication

> These parameters are config-file-only and have no UI controls.

| Parameter | Config Key | Default | Description |
|-----------|-----------|---------|-------------|
| Temporal overlap threshold | `echo_temporal_threshold` | `0.5` | A local mic segment and a remote segment are compared only when they overlap in time by more than this fraction (0–1) of the shorter one (`overlap / shorter_segment`). Remote segments of every remote speaker are candidates. |
| Text similarity threshold | `echo_text_threshold` | `0.7` | A local segment MATCHES a remote one when their word-level Jaccard similarity (0–1) is above this. Also the containment threshold (fraction of the local words found in the remote text, for a short excerpt of a long remote segment) and the threshold for the Jaccard against all the overlapping remote segments joined. |
| Local-lead margin (#252) | `echo_local_lead_margin_seconds` | `0.1` | Who is late. Per local cluster, the median over its matched near-identical lines (word overlap with one remote line above `echo_text_threshold`; containment and joined-window matches are not timed) of (local start − start of that remote line). Judged per chunk. The local side LEADS only with at least 5 such lines (`minimumLagPairs`), a third of the matched lines timed (`minimumTimedShare`), two thirds of them each leading by more than this (`minimumLeadingShare`) and their median too: it is then the original and the remote holds the copy (a far end that returns the user's voice — a room system or speakerphone without echo cancellation). Such a cluster is never echo, whatever its share, its timed lines there are not flagged except a line whose own lag trails by more than this (that line and untimed matches keep the per-line rules), and its verdict records `reason: "local_leads"`. Valid range 0–1 s; a value outside it is logged once at load and the default used. **Chosen from one direction of data only:** #242's bleed trailed the remote by a median +0.08 s (IQR 0.00–0.08 s, 80 pairs); a round trip that returns the user's voice is expected at 0.15 s or more (0.4–0.6 s seen once on AirPods). 0.1 s sits 0.18 s from the bleed median and 0.05 s inside the shortest expected round trip. **It needs a real recording of the mirror case to confirm.** A larger value lets more of the mirror case through as echo; a value at or near 0 risks reading a bleed cluster whose two channels are offset by a constant capture latency as the original (its echo lines then stay visible). |
| Embedding cosine threshold (**deprecated, ignored**) | `echo_embedding_threshold` | — | Still read and written back, so an existing config file keeps working; it no longer changes anything (#242). The voice similarity is recorded as evidence (`metadata.echo_clusters[].embedding_similarity`) and decides nothing. The key will be removed in a later release. |

The echo check a re-detect runs from the rename dialog (#243) uses the thresholds above as configured: the dialog passes `echo_temporal_threshold`, `echo_text_threshold` (#265) and `echo_local_lead_margin_seconds` (#252) from the config file. So does the check before minority absorption (#249).

The cluster rule has three constants. They are **not** config keys (`EchoDeduplicator`):

| Constant | Value | Meaning |
|----------|-------|---------|
| `clusterShareThreshold` | `0.5` | A local cluster (one diarized speaker label on the mic side, per chunk) is echo when at least this share of its duration is in matched segments. |
| `clusterMinimumSeconds` | `30` | A cluster with less speech than this is not judged as a cluster. |
| `minimumWordsOutsideEchoCluster` | `3` | Outside an echo cluster, a matched segment is flagged only when it has this many words or more (whitespace-separated words holding a letter or digit). In an echo cluster every matched segment is flagged, whatever its length. |
| `minimumLagPairs` | `5` | Who is late (#252) decides only over at least this many timed (near-identical) pairs in a chunk: line placement is good to 0.3 s and about one pair in eight is placed more than 0.2 s off, because the two channels are segmented differently. Fewer, and the per-line rules below decide. |
| `minimumTimedShare` | `1/3` | ... and only when the timed pairs are at least this share of the cluster's matched lines in that chunk: a few timed pairs do not judge a cluster of many matches. |
| `minimumLeadingShare` | `2/3` | ... and only when at least this share of the timed pairs each lead by more than the margin, as well as their median. |

Outside an echo cluster a matched segment is also flagged only when it can be an echo copy (#365). Constants, **not** config keys (`EchoDeduplicator`):

| Constant | Value | Meaning |
|----------|-------|---------|
| `AcousticCoupling.uncoupledBelowLiftDB` | `15` dB | Where the far end was measured less than this above the mic's floor (`far_end_lift_db`), the mic did not hear it, and a matching line there is not flagged. Measured on every dual-stream chunk since #374, with `mic_echo_cancel` on or off (`FarEndLift`, levels only), per window of `FarEndLift.windowSeconds` (120 s) every `hopSeconds` (30 s); a line is held back when at least one window over it is measured and every measured one is below this (an unmeasured window is no evidence either way). On the owner's real headphone calls 5 windows read 7.1–9.6 dB, inside the unmeasured band: under 15, so they count as uncoupled. The same value as `EchoReduction.audibleEchoLiftDB` (#361). Measured: about 0–3 dB on headphones, 27–32 dB on loudspeakers. **The band between is unmeasured** (a quiet loudspeaker in a noisy room could lift 7–15 dB): a lift there holds the line back, so an echo line would stay visible. Measure such a call before moving the line. No measure (no far end with audio, a read that failed, too little far-end speech, or a transcript written before #374 without cancellation) holds nothing back. |
| `echoTimingToleranceSeconds` | `0.3` s | How far apart the two channels' recognisers may place the same sound. A line not carrying an earlier remote line's words is not flagged when it starts more than this before the remote speech it overlaps (an echo never precedes its source); remote lines starting within this after it can lend it their first words. |
| `maximumEchoDelaySeconds` | `0.5` s | The longest loudspeaker-to-mic delay (`LocalVQEEchoCanceller.maxDelaySamples`). Remote lines that ended within this plus the tolerance (0.8 s) before a line can lend it their last words. A line with as many words as all the remote speech it overlaps is not flagged when it starts later than 0.8 s after it: a full repetition starts once the far end has said it. A line with more words than the speech it can hold is never flagged (a repetition adds words). |

Words are compared after `EchoTextNormalizer` (#363): case, punctuation, digit groups and English number words to digits. Not configurable; see docs/pipeline.md, "Word normalisation".

---

## Audio Archive

| Parameter | Config Key | Default | Description |
|-----------|-----------|---------|-------------|
| Archive bitrate | `archive_bitrate_kbps` | `64` | AAC encoding bitrate in kbps for the stereo archive file (L=mic, R=system). Lower values save space at some quality cost. |
| Archive storage limit | `audio_archive_limit_hours` | `15` | Maximum total hours of `.m4a` audio to keep in the recording directory, **across all its day folders** (#224; before, each day folder was weighed alone and nothing was ever deleted across days). When exceeded, the pass after each recording deletes the oldest Parley archives first (an `HHmmss[-…].m4a` directly in a `yyyy-MM-dd` folder; any other `.m4a` in the folder counts towards the limit, as Settings shows it, but is never deleted). Transcripts are never deleted: each one whose audio went gets a `metadata.audio_removed` mark, and the completion notice says how many older recordings lost their audio. Neither is the audio of the recording just made, nor of a session that is still being recorded, processed or awaiting recovery (#230): usage can stay over the limit until it finishes. A chunk's own pass during a recording still weighs only its day folder. |
| Merge chunked audio | `merge_chunked_audio` | `true` | When true, concatenates per-chunk `.m4a` files into a single archive at the end of a chunked session. Uses AVFoundation passthrough (lossless) where possible, falls back to AAC re-encode. Set to `false` to keep individual chunk files. |

---

## Summary

All summary fields are nested under the `"summary"` key in config.json. The entire block is optional; omitting it disables summarization.

| Parameter | Config Key (under `summary`) | Default | Description |
|-----------|------------------------------|---------|-------------|
| Enabled | `enabled` | — | `true` to generate a `-summary.md` file after each session. Required field when the `summary` block is present. |
| Provider | `provider` | `"openai"` | LLM backend. Values: `"openai"` (OpenAI-compatible `/v1/chat/completions` — covers OpenAI, Claude proxy, Ollama), `"lmstudio"` (LM Studio native REST `/api/v1/chat` with per-request context_length). |
| Endpoint | `endpoint` | — | Base URL of the API server (e.g. `"http://localhost:1234"` for LM Studio, `"https://api.openai.com"` for OpenAI). Required. |
| API key | `api_key` | — | Bearer token sent in the `Authorization` header. Leave empty for local servers that don't require auth. Required field. |
| Model | `model` | — | Model identifier as expected by the provider (e.g. `"gpt-4o"`, `"llama-3-8b-instruct"`). Required. |
| Context length | `context_length` | `null` | Maximum context window in tokens to advertise to the provider. When `null`, the provider uses its own model default. Primarily relevant for `lmstudio` which passes this per-request. |
| Context overhead percent | `context_overhead_percent` | `10` | Safety margin (%) added to estimated input token count before computing fit. Prevents context overflows from estimation error. |
| Max output tokens | `max_output_tokens` | `2048` | Tokens reserved for the summary response. Subtracted from the usable context window when deciding how much transcript to include. |
| Request timeout | `request_timeout_seconds` | `600` | Seconds a single summary request may take before `URLSession` gives up. **Deliberately far above URLSession's implicit 60 s**: that default governs a *network* call, and this one drives a LOCAL model that routinely needs minutes. Measured on one transcript — cold (model not loaded) 36 s, warm 13 s, the failure that motivated this 60.5 s — so a cold load plus ANE/GPU contention from the ASR that just finished can exceed 60 s on an ordinary meeting. A timeout here surfaces as "The model took too long to respond", not as a file error (#173). |

### Summary route and on-device notes

Three top-level keys (not under `summary`), so an older build that does not know them still decodes the `summary` block (docs/specs/zero-setup-summaries.md §3). `SummaryRoute.resolve` is the only place that reads them.

| Parameter | Config Key | Default | Description |
|-----------|-----------|---------|-------------|
| Summary model | `summary_model` | absent | `"apple_intelligence"` (Apple's on-device model), `"own_endpoint"` (the `summary` block), `"off"`. **Absent** = an install from before the key: the `summary` block alone decides, as before (`enabled` with a non-empty `endpoint` → endpoint, else off). `own_endpoint` applies the same test. An unknown value reads as `off`. Choosing anything but `own_endpoint` also saves `summary.enabled = false` (endpoint and model kept), so an older build cannot resume sending transcripts; choosing `own_endpoint` sets it back to `true`. Settings' Save computes the block with `SummaryRoute.savedSummaryConfig`: kept disabled (never removed) when the endpoint is off or another route is chosen, removed only when no endpoint and no model were typed. Nothing switches route at run time. Until the on-device provider ships (PR 2), `apple_intelligence` writes no summary. |
| Name recordings from the summary | `summary_names_recordings` | `"on"` | `"on"` / `"off"`; an unknown value reads as `off`. Lets the summary's suggested title name a recording whose name is empty, or the app's own "<App> call" (compared trimmed; a typed or calendar name that reads the same is kept), unless the rename dialog named it (`SuggestedTitlePolicy`). Not applied yet (PR 3). |
| Models prompt seen | `models_prompt_seen` | `0` | The model-catalog revision whose "New models available" prompt was answered. Not read yet (M2). |
| Kept synced recordings folder | `accepted_synced_recordings_folder` | `""` | The recordings folder the owner chose to keep although a cloud service syncs it (iCloud Drive incl. Desktop & Documents, or a `~/Library/CloudStorage` provider; `RecordingsFolderSync`). The very path: empty means none kept, a different folder is warned about again. The warning (Setup, Settings, the menu, one notification per launch) only says it; nothing is ever moved. A wrong type reads as `""`. Set by "Keep This Folder". |

Constants of the on-device map-reduce (not config keys):

| Parameter | Code | Value | Description |
|-----------|------|-------|-------------|
| Reply reserve | `TranscriptChunker.outputReserveTokens` | `700` tokens | Kept free in the window for each call's reply, and the reply cap. |
| Window margin | `TranscriptChunker.marginShare` | `8 %` | Of the context window, kept free beside instructions, schema and reply. Chunk budget = window − instructions − schema − reply − margin: about 2,600 tokens at 4096, 6,400 at 8192. Never below `minimumBudget` (200). |
| Schema allowance | `MapReduceSummarizer.schemaTokenAllowance` | `320` tokens | The guided-generation schema's share of the prompt. |
| Size estimate | `TranscriptChunker.estimateCharsPerToken` / `uncountedCharsPerToken` | `3.0` / `2.5` | Characters per token before a chunk is counted; 2.5 where the OS cannot count (before macOS 26.4). The first exact count replaces the estimate (never below 1.0). |
| Trim rounds | `TranscriptChunker.maxTrimRounds` | `3` | Exact counts per chunk at most while trailing turns are dropped. |
| Overflow splits | `MapReduceSummarizer.maxSplitDepth` | `2` | A chunk the model says is too long is halved, between turns (or lines), at most twice. |
| Rate-limit waits | `MapReduceSummarizer.retryDelays` | `5 s, 15 s, 45 s` | Then the job fails as transient. |
| Duplicate overlap | `MapReduceSummarizer.duplicateOverlap` | `0.8` | Word Jaccard (`EchoTextNormalizer.words`) at which two items merge with both citations; two actions with different owners never merge. |
| Carried gist | `MapReduceSummarizer.carriedGistCharacters` | `200` | The previous chunk's gist, as carried into the next map prompt. |
| Reduce groups | `MapReduceSummarizer.maxReduceDepth` | `2` | Levels of group reduces when the gists are too long for one overview call. Past them, the last points are left out of the overview prompt until it fits, and a single point too long is cut. No overview call at all when the map found nothing. |
| Reduce item share | `MapReduceSummarizer.reduceItemShare` | `0.5` | Of the overview prompt's budget, the most the decisions, action items and questions take (in that order, each list cut at the first that does not fit); they reach the file from the notes either way. |
| Failed share | `MapReduceSummarizer.failedShareLimit` | `0.5` | Failed chunks holding this share of the speech or more: no summary; less: a partial one with the failed time ranges. |
| Title rules | `SuggestedTitlePolicy.maxLength` / `minGroundedShare` / `groundedWordLength` | `60` / `0.5` / `4` | A suggested title is one line of at most 60 characters, not generic, and at least half its words of 4+ letters occur in the transcript. |

---

## System

| Parameter | Config Key | Default | Description |
|-----------|-----------|---------|-------------|
| Launch on startup | `launch_on_startup` | `true` | Settings' "Launch at Login" toggle: registers Parley as a login item (`SMAppService`). Separate from crash protection: the KeepAlive LaunchAgent at `~/Library/LaunchAgents/eu.fmasi.parley.plist` is verified and repaired at every launch whatever this says, and removed on Parley's own Quit only by the instance holding the single-instance lock. |
| Agent access | `agent_access` | `"off"` | Settings → Agents' "Let AI agents on this Mac read your meetings" (turning it on asks first). Whether AI agents on this Mac may search and read the meetings through Parley's MCP server (`Parley mcp`, #152). `"read"` lets them search and read every transcript and summary, never change one; `"off"` answers every tool call with how to turn it on (the tool list is still served). **Anything but exactly `"read"`** (an unknown word, another type, `null`) **is `"off"`** and never stops the rest of `config.json` from loading. A running server reads the key again when the file changes, so a Save takes effect on the next call. |
| Suppress capture warning | `suppress_capture_warning` | `false` | When `true`, hides the capture interruption warning dialog shown after XPC crash recovery. |
| Model update check | `model_update_check_enabled` | `false` | Settings' "Check for Model Updates Online" toggle: shows Check Now, which asks Hugging Face whether any file Parley loads changed since the download (a new file is not an update, #349). Nothing checks in the background, and nothing is downloaded unless the user chooses Re-download Model and saves. Off by default so the app stays fully offline. |
| Chunk processing QoS | `chunk_processing_qos` | `"utility"` | `DispatchQoS` class used for background chunk processing (transcription + diarization). Values: `"userInteractive"`, `"userInitiated"`, `"utility"`, `"background"`. Unknown values fall back to `"utility"`. Capped at `"utility"` while the Mac is hot (thermal state serious or critical) or in Low Power Mode, when chunks are also processed one at a time (`ProcessingPolicy`, docs/pipeline.md "Thermal and Low Power Mode"); a lower value is kept. FluidAudio's diarizer workers run at user-initiated whatever this says (gotcha 122). |
| Meeting sensing | `meeting_sensing` | `"prompt"` | `"prompt"` offers to record when a known meeting app or browser starts using the microphone (an island panel, the menu-bar icon and an in-menu banner), and offers to stop when every watched call app has released the mic for 30 s. `"off"` disables sensing. **Never auto-records or auto-stops** — every recording still starts from a click. Airgapped: reads only which local process holds the mic (Core Audio process objects), no audio, no network. Missing key = `"prompt"`. The timings are fixed constants, not config keys: 30 s of release before a stop offer (`MeetingSenseEngine.stopDebounce`), a 10 s re-read of the watched apps' mic state while a recording has one (`MeetingSensor.releaseRecheck` — the fallback for HAL release listeners that may not fire; armed only while a watch is, never when idle), 20 s before the island collapses to a pill (`MeetingIslandCollapse.delaySeconds`), and 5 minutes before the same app's offer expands again rather than appearing compact (`MeetingSenseEngine.expansionCooldown`). Which apps are recognised is the reviewable table in `TranscriberCore/MeetingApps.swift` (FaceTime is deliberately excluded). |
| Ignored meeting apps | `meeting_sensing_ignored_apps` | `[]` | `MeetingApp` family ids (`us.zoom.xos`, `com.microsoft.teams2`, `com.cisco.webexmeetingsapp`, `com.hnc.Discord`, `com.tinyspeck.slackmacgap`, `com.google.Chrome`, `com.apple.Safari`, `company.thebrowser.Browser`, `com.microsoft.edgemac`, `org.mozilla.firefox`) that sensing never offers to **start** a recording for. Set by "Never ask for <App>" in the island's menu, listed and removed in Settings > General > Meeting Detection; a change applies at once (an offer on screen for an app just added goes away; an app just removed that is using the mic is offered). An app in the list is still watched during a recording you start yourself, so the **stop** offer still appears when its call ends (ignoring stops the nagging to start; a recording left running is the costlier mistake). Read tolerantly: a non-string element is skipped, a value that is not an array reads as `[]`, an id no app has is kept and does nothing. Missing key = `[]`. |
| Live transcript | `live_transcript` | `"off"` | `"on"` asks for a draft of the call while it records (#406, docs/specs/live-transcript.md); `"off"` shows none. Anything but exactly `"on"`, of any type, reads as `"off"` and never stops config.json from loading. **M1 only: the key is read and nothing acts on it yet.** The tier comes from the Mac's memory class (`SettingsProfile`): up to 8 GiB finished parts only, more streaming (provisional, owner decision). The preview never feeds, replaces or changes the record. |
| Mic echo cancellation | `mic_echo_cancel` | `"off"` | `"on"` cancels the speaker echo in each dual-stream chunk's mic WAV before the local stream is transcribed and diarized (LocalVQE v1.4-AEC, #342); `"off"` leaves the mic as recorded. An unknown value reads as `"off"`. **No Settings toggle on purpose, for now: edit `config.json`.** The raw mic stays the archive and the speaker-sample source; only ASR and diarization of the local stream read the cleaned copy (a scratch WAV, deleted afterwards). Failure, or a build without the model, uses the raw mic and records the informational `echo_cancel_failed`. Runs on-device from a bundled 0.7 MB model verified by SHA-256 at load: no download, no network. The `NearEndGuard` thresholds are fixed constants, not config keys: 100 ms frames; the far end counts as silent below -55 dBFS for +-0.5 s; the mic has sound at or above -45 dBFS; a frame cleaned 20 dB or more quieter than the raw mic is reverted to the raw mic; 50 ms crossfades. Also fixed (#361): the echo delay is estimated over the whole chunk and never above 500 ms (`LocalVQEEchoCanceller.maxDelaySamples` = 8000); a chunk is `echo_cancel_ineffective` when the raw mic rises 15 dB or more above its floor (10th percentile while the far end is below -55 dBFS) while the far end talks (`EchoReduction.audibleEchoLiftDB`) and the median reduction there is under 10 dB (`ineffectiveBelowDB`), judged on at least 30 s of the far end talking (reference at or above -40 dBFS; reduction frames also need the mic at or above -50 dBFS). |

---

## Diarization

Diarization is performed by `FluidAudioDiarizer` (pyannote segmentation + WeSpeaker embeddings + VBx clustering). All keys below are optional; **the defaults are correct and none of these need to be set.** They exist so a bad recording can be diagnosed without a rebuild.

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `diarization_exclude_overlap` | bool | `true` | Exclude overlapped speech when computing speaker embeddings. **Do not set this to `false`.** Including overlap makes each embedding a blend of the voices present, so they all converge and every speaker collapses into one cluster. Measured on AMI ES2004a (4-speaker reference meeting): `false` → **1 speaker**, `true` → **4 speakers**. (That was before FluidAudio 0.16 fixed its inverted threshold. Since FluidAudio 0.18.7 fixed VBx, that file no longer separates the two settings at any cut (gotcha 108). Keep it `true`: it is pyannote's and FluidAudio's default, and other audio has not been measured.) The app logs a warning if you set it explicitly to `false`. |
| `diarization_compute_units` | string | `"all"` | Where the diarizer's segmentation, embedding and PLDA models run. `"all"` lets Core ML choose: on Apple silicon the GPU, the fastest and the largest footprint. `"neural_engine"` gave identical speakers at about half the diarizer's memory (30-min chunk, whole pipeline, M5 Pro: peak footprint 1.41 → 0.88 GB, 35 → 38 s); `"cpu_only"` about the Neural Engine's memory at twice its diarizer time (three times the GPU's). An unknown value reads as `"all"`, with a warning in the log. Applies to recording, crash recovery, the CLI and Re-detect. A trade-off to measure per Mac (the M1 Air's Neural Engine is older): no Settings UI. |
| `diarization_clustering_threshold` | float | `0.6` (FluidAudio) | Euclidean distance threshold for unit-normalized embeddings. **Lower** = stricter = more speakers kept apart; **higher** = more merging. Before FluidAudio 0.16 the library applied it inverted (the default 0.6 cut at an effective 0.894); since 0.16 it is applied as documented, so the same number now splits more. FluidAudio 0.16 also assigns embeddings with `constrainedAssignment` (default on). |
| `diarization_max_speakers` | int | unset | Upper bound on speakers per stream, passed to VBx. Leave unset unless the true count is known. A value of `0` or `1` will collapse every speaker into one. It is a **ceiling** (FluidAudio 0.18.7: VBx regroups only when its own count falls outside 1…N, gotcha 126): on a file whose unbounded default yields 1 speaker, values of 2/3/4 gave exactly 2/3/4, but a clusterer that finds 2 voices where 4 were stated stops at 2. The rename dialog's per-channel speaker count goes here first; a re-detect that finds fewer than stated then regroups at exactly the stated count (`SpeakerCountRescue`, below). |
| `diarization_min_speaker_share` | float | `0.05` | Share of a stream's speech below which a diarization cluster is absorbed into the dominant speaker, provided one cluster holds at least 50% of the stream. Removes the fragments the clusterer invents from short utterances. On the mic stream a cluster the echo check judges to be the other side through the loudspeakers is exempt (#249): it is never absorbed and nothing is absorbed into it (the check runs on the raw clusters first, with `echo_temporal_threshold` / `echo_text_threshold`, whenever absorption would take a cluster). Measured: real fragments came in at **3.5%** and **2.1%** of their stream, a real second speaker at **40%**; embedding similarity cannot separate those cases (cosine 0.4030 vs 0.3987) but duration can. Absorption is skipped entirely when the user states a speaker count via **Re-detect in the rename dialog** — that path forces the count and turns absorption off together. Note this does **not** apply to `diarization_max_speakers`: setting that knob constrains the live recording path's clustering but leaves absorption running, so a cluster under this share is still absorbed even though you named a speaker count. The two are deliberately different — `diarization_max_speakers` is a standing default across every recording, while Re-detect is a statement about one specific recording the user is looking at. Set to `0` to disable. Values above **0.25** are clamped back to the default and logged: past that point the rule absorbs a median participant rather than a fragment, since absorption only runs when some cluster already holds >=50%. |
| `speaker_count_local` / `speaker_count_remote` | int | absent | **Written into the transcript, not read from config.** The people the user stated for a channel at its last re-detect from the rename dialog (#67, #407). Until #407 it held the count found instead; a transcript without `speakers_found_<track>` is read that way (the rename dialog's pre-fill, `EchoNotice.Findings`). Absent on transcripts that were never re-diarized. |
| `speakers_found_local` / `speakers_found_remote` | int | absent | **Written into the transcript, not read from config.** How many people that re-detect found on the channel (#407), beside the count stated: they differ when the clusterer found fewer voices than stated and the regrouping (`SpeakerCountRescue`) could not make up the difference, which the dialog then says in plain words. It counts people: not `Unknown`, and not a cluster the echo check judged to be the other side's voice through the speakers (#243), so it can be lower than the number of labels on the channel, and 0 on a mic channel that holds only echo. Not `speaker_count_found_…`: every reader of `speaker_count_` takes what follows it for a channel. |
| `redetect_candidates_local` / `redetect_candidates_remote` | list | absent | **Written into the transcript, not read from config.** The voices a re-detect's regrouping refused for likeness alone (`SpeakerCountRescue.maximumSimilarity`) that the rename dialog offers to keep apart (#407 follow-up, `RedetectCandidates`): per candidate `id` (from 1 on the channel), `lines` (each line it would take as `[start, end]`), `seconds`, `folds_into` (the label they were in when written) and `likeness` (the cosine that refused it, 3 decimals). Never a voice vector. Written in the re-detect's own write and replaced by the next re-detect of the channel; an answer takes its candidate out (Keep as a separate speaker also moves the lines to a new label and adds the people that made, one, to `speakers_found_<track>`; when that passes `speaker_count_<track>`, the count stated is raised to it: the user's Keep says who was there); absent when there is none. A candidate is never one whose lines, alone or with the channel's earlier candidates, are every line of a speaker; a Keep that would empty one (`wouldEmpty`) or that no longer matches the transcript (`stale`) moves nothing and drops it, and a Keep or Leave merged is matched to the record by number AND lines, since numbers restart at each re-detect. |
| `rediarized_channels` | [string] | absent | **Written into the transcript, not read from config.** The channels (`"local"` / `"remote"`) a re-detect has rewritten, each once. Absent on transcripts that were never re-diarized. A rename reads it: flagged segments on a listed channel keep their label (the unattributed one, or an echo cluster's — #296), those on the other channels are renamed (#245). |

Fixed, not configurable via `config.json` (set in `FluidAudioDiarizer.makeOfflineConfig`, snapshotted by `GoldenConfigTests`):

| Setting | Value | Why |
|---------|-------|-----|
| `postProcessing.exclusiveSegments` | `true` | One speaker at every instant, as word attribution, echo dedup and the speaker-count merge expect. FluidAudio's own default is `false` since 0.18.2 (gotcha 103). |
| `segmentation.batchSize` | `8` (FluidAudio: `32`) | Segmentation windows per Core ML call. Output is bit-identical to 32 (segments, labels, embeddings), so it is not a key: there is no trade-off to choose. Peak footprint of one diarization, M5 Pro, 2026-11-24: AMI ES2004a (17.5 min) GPU 1049 → 708 MB, Neural Engine 589–619 → 306 MB; 30-min file GPU 1077 → 755 MB, Neural Engine 677–679 → 362 MB. Time within noise (gotcha 104). The `diarization_compute_units` figures above were measured at 32. |


### Re-detect at a stated count (#407)

Hardcoded in `SpeakerCountRescue` (not `config.json`). When a re-detect finds fewer people than stated, the channel's analysis is regrouped at exactly the stated count plus the echo voices found (`clustering.numSpeakers`, gotcha 126). A regrouped voice counts as a person only when it clears both constants below. The regrouping is used only when more people hold than the clustering found, its echo voices hold at least as much of the echo as the clustering's (to `coverageTolerance`, 0.05 s: the same lines summed in another order), and they were handed no person (`judge`). A line is followed from one diarization to another by its place in the transcript: the regrouping is refused when the merge-back folded into an echo voice a voice that held as a person (20 s of turns) whose lines the echo check would not call echo (under half matched, `personsFolded`), or when 20 s or more of lines that match nothing on the other side sat in a person, in the clustering or in the regrouping, and now sit in an echo voice (`handedToEcho`): the clusterer can put a person in the echo voice itself, and a person who sounds like the other side is folded into it. Lines that only move among echo voices, unattributed speech and voices too short to be anybody are not counted, so the echo's own lines the text check missed (residue, hundreds of seconds on a long call through the speakers) can move from one echo voice to another freely. Residue a person's voice held in the clustering is counted when the regrouping puts it in an echo voice: lines cannot tell it from a person's, and such a regrouping is refused, the count left short and said.

| Constant | Value | Why |
|----------|-------|-----|
| `SpeakerCountRescue.minimumSpeechSeconds` | `20` s | Seconds of turns a voice needs. The real voices the regrouping recovered held 21, 27, 30, 33, 33 and 43 s; the pieces it cut from one voice mostly held under 20 s, but two held 27 and 36 s (margins below). The same 20 s speaker memory asks before it recognises anyone, and the most of a person's lines the echo voices may be handed. |
| `SpeakerCountRescue.maximumSimilarity` | `0.4` (cosine) | The most a voice's centroid may be like another's, an echo voice's included, and still be another person. Between clusters at least 80% one voice: pieces of one voice 0.21–0.95 (five at or under 0.4, holding 3, 3, 8, 18 and 36 s); two people −0.04–0.44; a person and the other side through the speakers −0.07–0.30. The recovered voices sat at 0.37 or less to every other (the five on a remote channel at 0.36–0.37). |
| `FluidAudioDiarizer.warmStartFa` | `0.07` | FluidAudio's `clustering.warmStartFa`, pinned to its 0.18.7 default (0.18.8 made it 0.1). At 0.1 the AMI re-detect harness over-split single-speaker channels (7 own over-splits against 2) and recovered 1 voice instead of 6 (gotcha 126). Hardcoded; clustering only, so no cache key changes. |

Measured with the real diarizer (FluidAudio 0.18.7, release models) on 2026-12-21, as a re-detect runs it (`prepare` once per mix, as the dialog keeps it; the clustering at each stated count, one more on the mic channel; `cluster(_:exactly:)`; `SpeakerCountRescue.judge`), with the echo judged by its share and 30 s floor on the ground truth instead of the words. The mixes are of AMI ES2004a's and IS1009a's four headsets, each gated to the frames its speaker dominates (speech per speaker: ES2004a 257 / 252 / 200 / 77 s, IS1009a 418 / 297 / 67 / 55 s). "Call band" is 300–3400 Hz; "laptop mic" a 2.5 kHz resonant low-pass over two voices; a mic channel is this side's headsets plus the two who speak most played through a laptop speaker (call band, reflections at 11, 23 and 41 ms, 120 ms late, −10 dB). Each mix is re-detected at the people it holds and above: a user who overstates, the clustering at the true count. `tools/redetect-count/measure.sh` fetches the headsets and runs it again (about 15 minutes; the env-gated `RedetectCountMeasurement` suite), writing the full table with every cluster's purity and every cosine, and what two other rules would have done with the same regroupings (run again once the echo guard followed lines instead of sums: the same answers in every run):

| Mix (each meeting) | Stated | Found | What the regrouping did |
|--------------------|--------|-------|-------------------------|
| 4 people: clean, two on one laptop mic | 4 | 4 | not run |
| 4 people, call band | 4 | 4 | ES2004a: not run. IS1009a: the clustering found 3; the 4th recovered (33 s, cosine ≤ 0.37) |
| 4 people, clean or call band | 5, 6 | 4 | not used where the clustering found 4. IS1009a call band (it found 3): the 4th recovered at both (30 and 27 s), no 5th |
| 4, call band, one cut to 120 s | 4 | 4 | ES2004a: not run. IS1009a: the clustering found 3; the 4th recovered (33 s) |
| 4, call band, one cut to 60 s, one to 30 s sharing a laptop mic | 4 | ES2004a 4, IS1009a **3** | ES2004a: the 30 s voice recovered at 21 s. IS1009a: no 4th voice held; the shortfall line |
| 4, call band, one cut to 25 s | 4 | **3** | no 4th voice held (both meetings); the shortfall line |
| 3 people, clean or call band; one cut to 120 s | 4, 5 | 3 | not used |
| 2 people, clean or call band | 3, 4 | 2 (ES2004a call band: **3**) | not used. ES2004a call band: the clustering itself over-split (3 of 2), and a 36 s piece of one voice held (below) |
| 1 person, clean or call band | 2, 3 | 1 | not used |
| mic: 1 person + the other side | 1 | 1 | ES2004a: not run. IS1009a: the clustering put the person inside an echo voice (0 found); recovered, 43 s |
| mic: 1 person + the other side | 2, 3 | 1 | not used. ES2004a at 2: a 27 s piece of the person held (below) |
| mic: the other side only | 1 | 0 | every voice an echo voice; "Found no voice on this channel but the other side's echo" |
| mic: 2 people (one cut to 30 s) + the other side | 2 | **1** | ES2004a: the 2nd held (25 s) but its echo voices held less of the echo than the clustering's, so it was refused. IS1009a: the 30 s person gave 16 s of turns, under the floor |
| mic: 2 people + the other side | 3, 4 | 2 | not used |

The regrouping gave more people than there were in no run, and never counted the other side's voice as a person. In the 40 runs where the user overstated and the clustering found the true count, no regrouping was used. But the margins are thin, and neither constant separates a piece of one voice from a quiet real one: two pieces cleared both, and neither was stopped by a rule aimed at it. A 36 s piece at 0.33 (ES2004a, 2 people, call band, stated 4) was not used only because the clustering had already split the same voice (3 of 2): had it found the two people, the regrouping would have been used and said three. A 27 s piece of the person, 64% one voice, at 0.38 (ES2004a mic, 1 person stated 2) was refused because its echo voices held 5 s less of the echo than the clustering's. On the same 52 regroupings, a likeness limit of 0.3 stops both pieces and recovers 1 voice of the 6 (it merges real people too: two people sat at up to 0.44); a 40 s floor for a voice above 0.3 stops both and recovers 1 of the 6 (every voice recovered on a remote channel held 21–33 s at 0.36–0.37). A 30 s floor would lose two of the six (21 and 27 s) and still keep the 36 s piece. Neither alternative invented a person either. The constants stay at 20 s and 0.4 until the owner decides between the recoveries and the margin.

**What the limit refuses is offered, not adopted (#407 follow-up, `RedetectCandidates`).** On a real call (remote channel, stated 4, the clustering found 2) the regrouping found the two missing people, confirmed by ear, at 0.907 (535 s) and 0.524 (59 s) to the voices they were split from; 0.4 folded both back. The rename dialog now offers each voice the limit refused for likeness alone (20 s of turns or more, no echo rule against it) to keep apart or leave merged. Run again on 2026-12-22 with the same mixes (`measure.sh` now lists every voice that would be offered, scored by the ground truth, and the limits 0.45–0.6 on the same 52 regroupings):

| What the 0.4 limit refused (offered) | n | Cosine min / median / max |
|---|---|---|
| A piece of the voice it folds into | 26 (24 in overstated runs) | 0.532 / 0.904 / 0.953 |
| A person another voice already holds (keeping it apart would split them) | 1 (overstated) | 0.439 |
| Either cluster under 80% one voice | 14 (9 in overstated runs) | 0.468 / 0.889 / 0.951 |
| A person no other voice holds | 0 | — |
| The 6 voices recovered under 0.4, to their nearest other voice | 6 | 0.083 / 0.370 / 0.371 |

| Limit | Regroupings used | Voices recovered | Used and wrong | Overstated runs (40) used |
|---|---|---|---|---|
| 0.4 (in use) | 6 | 6 | 0 | 0 |
| 0.45 | 7 | 6 | 1 (IS1009a 2, call band, stated 4: 3 of 2) | 1 |
| 0.5 | 7 | 6 | 1 (the same) | 1 |
| 0.55 | 8 | 6 | 2 | 2 |
| 0.6 | 10 | 6 | 4 | 4 |

No limit from 0.4 to 0.6 recovers a voice more on these mixes; each step adds a wrong adoption. The real call's two voices (0.524, 0.907) sit inside the range of AMI's pieces of one voice (0.532–0.953), which is why the limit cannot tell them apart and the user is asked. The cost: in 26 of the 40 overstated runs at least one voice is offered that is no one new, so the samples must make a split of one voice easy to hear (RD-06–RD-08).

The echo stand-in cannot see one case the real check can miss: the echo of a second remote speaker whose lines matched no line on the other side, cut off as a voice of its own, is nobody's echo to the check (neither `EchoJudgement.coverage` nor the lines handed to the echo voices count it) and holds as a person when it clears the floor and the limit; it is unlike this side's voices (a person and the other side sat at 0.30 or less), so the likeness limit does not stop it. Nor can the stand-in see residue: its lines are the voiced 100 ms frames, and every frame of the other side counts as matched, so what it measures of `handedToEcho` is people's speech handed to the echo voices only. On a real call the check misses some of the echo's lines, and a regrouping that moves 20 s of them out of a person's voice into the echo voice is refused (above); how often that costs a recovery on a long call through the speakers is not measured here. RD-01–RD-05 in scripts/test-checklist.md check real calls.

### Who the invite lists (#408)

Hardcoded in `MeetingRoster` (not `config.json`). When the rename dialog opens, the calendar event of the recording's meeting is read through EventKit (full access only, `CalendarEventPicker.canRead`) and kept in the dialog's memory only. Nothing is written to the transcript and nothing leaves the Mac.

| Constant | Value | Why |
|----------|-------|-----|
| `MeetingRoster.minimumShare` | `0.25` | How much of the recording (from `recorded_at` to its last line) an event must cover to be its meeting. One covering event: it. Several: the one whose title gives exactly the recording's name, else the only one the user is a guest of, else none (a recording across two meetings offers nothing rather than the wrong invite). All-day, cancelled and declined events never count. |
| `MeetingRoster.maxOthers` | `10` | The most people on the other side the invite aims a count or offers names for. Above it the invite is a broadcast (an all-hands, a webinar), not a list of who speaks: nothing is offered. |
| `RosterHints.maxButtons` | `3` | Above this many names a card offers them in a menu instead of a row of buttons. |

Who counts: guests that are people (or of unknown kind), not declined and not "non-participant", and not a note-taker or recording bot (`MeetingRoster.noteTakerMarkers`, matched as whole words: "notetaker", "fireflies.ai", "read.ai", "tl;dv"…; "bot" only beside a word in `botContext` such as "zoom" or "meeting", since Bot is a surname). Entries are one guest when they share a `mailto:` address, else a URL and a name, else a name. An organizer not among the attendees counts only as the user; anyone else's name is offered but not counted. With no guest marked as the user (invited through a group or an alias), one of them is taken to be the user: the count is one less, never more, and the broadcast limit is on everyone listed (gotcha 128). The invite's count is offered for the other side as a button ("Invite lists 4: use 4") only when it is more than the voices found, and never once a re-detect stated a count on the channel; the stepper changes only on that click, and the mic's side is never offered one. An imported file, or a transcript with no `recorded_at`, asks nothing.

## Debugging

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `preserve_source_wav` | bool | `false` | Keep the uncompressed source WAVs after AAC archiving, so diarization/capture can be analysed on the raw audio. **These are large (~5.5 MB/minute per stream) and `StorageManager`'s quota only evicts `.m4a` archives — it will not reclaim them.** Diagnostic use only; turn it off afterwards. |
| `tap_auto_start` | bool | `true` | `kAudioAggregateDeviceTapAutoStartKey` for every aggregate the tap builds. `false` keeps the tap IOProc running continuously (zeros when idle), so "no callbacks" is never ambiguous (gotcha #78). The default is decided by measurement M-B (device item D-12). Sent to the helper before each start (`CaptureOptions`) and stamped into `captureStart` provenance. |
| `remote_exact_zero_soft_alarm_seconds` | int | unset (off) | Seconds of exact-zero remote audio after which the helper says "can't confirm" (`remoteCantConfirm`). Stays off unless the M-A census shows no call app renders exact zeros for a muted remote. When on, it speaks only while the tap's grant is not proven: a silence that follows real audio on the same tap never raises it (#333). |
| `debug_drop_tap_frames` | bool | `false` | DIAGNOSTIC: the helper drops every tap buffer before the heartbeat, reproducing Incident B ("expected but never delivered") on demand (device item D-04). **Never leave it on**: the remote side is not recorded while it is set. |
| `debug_skip_wav_sync` | bool | `false` | DIAGNOSTIC (#247): both WAV writers skip their periodic `fsync`; the header is still rewritten every 0.5 s. It exists for one A/B: whether that `fsync` is what stalls the capture callback (device item M-IO). **Never leave it on**: with the `fsync`, a power cut or kernel panic costs at most the last 0.5 s of audio; without it, whatever the OS had not flushed yet. A helper crash costs nothing extra (the data is already with the OS). Sent to the helper before each start (`CaptureOptions`), logged as a warning at start and stamped into `captureStart`. |

---

## Capture Reliability Detectors

The capture-reliability constants below are hardcoded (in `TranscriberCore` unless noted) and are **not configurable via `config.json`**. Design: `docs/superpowers/specs/2026-09-24-capture-reliability-design.md`. The only related `config.json` knobs are the four capture keys in Debugging above (`tap_auto_start`, `remote_exact_zero_soft_alarm_seconds`, `debug_drop_tap_frames`, `debug_skip_wav_sync`).

### Detection

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Exact-zero silence threshold | `ExactZeroRunMonitor.defaultThresholdSeconds` | `12` | Seconds of sustained exact-digital-zero mic samples before `micDigitalSilence` (e.g. lid closed on the built-in mic). |
| Tap zero-run check | `TapPermissionGuard` (`zeroThresholdSeconds`, the same `12`) | `12` | Seconds of exact-zero TAP samples before the helper re-reads the System Audio Recording permission (never an alarm by itself). Denied, not determined or unverifiable: reported. Authorized: one insurance rebuild per episode (`tapRecoveryRung`, `trigger: permissionInsurance`), and only while the grant is not proven. A tap that has delivered non-zero audio was granted access (the decision is made when its IO starts, gotcha #70), so its later zeros are silence: the check still runs, the rebuild does not (#333). The proof is withdrawn by any answer but authorized and by a rebuild made without an authorized answer. |
| First-frame threshold | `TrackLivenessMonitor.init` `firstFrameThresholdSeconds` | `5` | Seconds after the monitor is armed (start, rebuild, wake) with no heartbeat before `.neverDelivered`. For the tap the clock runs only while the gate is open. |
| Stall threshold | `TrackLivenessMonitor.init` `stallThresholdSeconds` | `3` | Seconds without a heartbeat, counted while the gate is open, before `.stalled`. Replaces `LivenessGapDetector.defaultGapThresholdSeconds` (deleted). |
| Gate debounce | `TrackLivenessMonitor.gateCloseTicks` | `2` | Consecutive closed ticks (at 1 Hz) before the tap's "another process is running output" gate counts as closed. A one-tick dropout neither clears an episode nor restarts a clock. |
| Watchdog tick | `LivenessWatchdogDriver` (helper) | `1` s | The liveness check and the gate probe run on this tick. The debounce counts ticks, so only the tick feeds the gate to the monitors. |
| Accelerator check | `LivenessWatchdogDriver.accelerate` (helper) | `1` s | After an aggregate event (`goin`→0, `stpd`, `diff`, `agrp`), a stall is reported if no heartbeat arrived in this time. An accelerator never triggers a blind rebuild. |
| Write-progress stall | `WriteProgressMonitor.stuckSeconds` | `5` | A track whose heartbeat flows but that writes nothing for this long raises its not-delivering alarm ("audio arrives but can't be recorded"). |
| Frame-count tolerance ratio | `FrameCountPlausibility.defaultToleranceRatio` | `0.10` | Allowed fractional deviation between a track's total recorded frames and its expected count from wall-clock elapsed time, at finalize. |
| Frame-count minimum elapsed | `FrameCountPlausibility.defaultMinimumElapsedSeconds` | `30` | Session must have run at least this long before the frame-count-vs-wall-clock check is judged (avoids false positives on very short sessions). |
| Frame-count minimum deficit | `FrameCountPlausibility.defaultMinimumDeficitSeconds` | `15` | Minimum absolute shortfall (seconds of missing audio) before a tolerance-ratio breach is reported, so a technically-out-of-ratio but tiny gap doesn't fire. |

### Callback timing (#247)

A measurement, not a detector: it changes nothing about the recording. Each tap and mic callback is timed per stage (`IOCycleStats`: queue wait, convert, pad, write, sync, check, total), from its start to the last clock reading before it returns.

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Overrun threshold | `IOCycleStats.overrunThresholdNanos` | `11.35` ms | A callback whose total is OVER this is counted as an overrun: the IO budget `coreaudiod` reported for the tap (#247). It was 8 ms until v0.9.1; healthy recordings logged 8.8–11 ms cycles that cost nothing. For the tap the total starts at the HAL's cycle start, so it includes the wait for the helper's audio queue; for the mic it starts at the callback's first line. |
| Overrun event interval | `IOCycleStats.overrunReportIntervalNanos` | `10` s | At most one `ioOverrun` event per track per this long. Every overrun is still counted (`remote_io_overruns` / `local_io_overruns` in `captureStop`). |
| Histogram resolution | `IOCycleStats.bucketCount` | `70` per stage | Four buckets per octave from 8.192 µs to 1.074 s, one below, one above. A percentile is the upper edge of its bucket, never above the exact maximum: at most 25 % over the true value, never under. The maximum and the overrun count are exact. |
| Periodic WAV sync | `WavFileWriter.syncInterval` | `500` ms | How often an append also rewrites the header and `fsync`s, per writer. `debug_skip_wav_sync` leaves out the `fsync` only. |

### Healing

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Rung backoff | `TapRecoveryLadder.backoff` | `[0.25, 0.5, 1, 2]` s | Delay before each ladder run after the first, which runs at once. |
| Fast window | `TapRecoveryLadder.fastWindowSeconds` | `15` | Rungs run within this window of the episode's start; past it the ladder gives up (alarm + slow retry). |
| Heartbeat deadline | `TapRecoveryLadder.heartbeatDeadlineSeconds` | `3` | After a rung succeeds, a heartbeat must arrive within this long (tokened to the rung), else the next rung. |
| Slow retry | `TapRecoveryLadder.slowRetrySeconds` | `60` | After a give-up, one tap rebuild this often while the gate stays open. |
| Rung budget | `TapRecoveryLadder.rungBudget` | `2` | Attempts per rung (aggregate rebuild, then new tap) per episode; rebuilds the ladder did not order count too. |
| Sustained health | `TapRecoveryLadder.sustainedHealthSeconds` (also `MicHealPolicy`) | `30` | A heal must hold this long before the episode ends and its budget is refunded; a stall sooner continues the episode. |
| Stuck rung | `TapHealer.stuckSeconds` | `5` | A rung that has not returned within this long raises `remoteRecoveryFailed`. |
| Mic reopen deadline | `MicHealPolicy.reopenDeadlineSeconds` | `8` | A mic reopen that has delivered no newer heartbeat by then raises `micNotDelivering` (stuck, or reopened but silent). |
| Sleep pause expiry | `SleepPauseClock.expirySeconds` | `30` | Awake seconds after an unclassified power-on (or after the pause, without power notifications) before the liveness pause ends on its own. |
| DarkWake pause expiry | `SleepPauseClock.darkPowerOnExpirySeconds` | `300` | The same bound after a power-on that read DarkWake (Power Nap). |

### Alarms and presentation

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Notify floor | `AlarmRealarmPolicy.notifyInterval` | `120` s | Per KIND, across episodes and clears: a kind notifies at once only if it has not notified within this long. Acknowledgeable kinds notify once and never re-notify. |
| Idle backoff | `AlarmRealarmPolicy.idleRenotifyInterval` | `120` → `600` → `3600` s | While not recording, a live alarm re-notifies after 2 min, then 10 min, then at most hourly. |
| "Later" snooze | `CaptureReadiness.repairSnooze` | `180` s | The alarm window (and the repair window) stays closed this long after "Later", unless a new kind arrives. |
| Repair-notification dedup | `AlarmRealarmPolicy.repairNotificationDedupWindow` | `30` s | The repair window skips its own notification when the alarm's notification for the same problem went out this recently. |
| Status poll | `RecordingCoordinator.statusPollInterval` | `5` s | The app pulls the helper's alarm snapshot this often while recording. 3 unanswered polls in a row raise `helperUnresponsive`. |
| Recovery confirmation | `RecordingCoordinator.recoveryConfirmationSeconds` | `60` | The XPC retry streak resets only after this long of confirmed frames following a restart. |

### Lifecycle

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Helper call deadlines | `AudioCaptureClient` (app), via `Deadline.swift` | start `15`, stop `20`, rotate `10`, mic switch `10`, status / drain / configure / power event / permission `3` s | Awake time (`SuspendingClock`): a Mac that sleeps through a call never times out at wake. |
| Helper start deadline | `CaptureLifecycle.startTimeoutSeconds` | `20` | The helper abandons a start that has not finished (longer than the app's 15 s, so the app gives up first). |
| Helper source stop | `CaptureLifecycle.sourceStopTimeoutSeconds` | `3` | How long a helper Stop waits for mic and tap to stop before abandoning them. |
| Writer-swap bound | `AbandonableStep.rotationTimeoutSeconds` | `3` | A rotation's writer swap on a stalled audio queue is abandoned after this (it never applies late). |
| Resume window | `RelaunchDecision.resumeWindow` | `180` s | A relaunch strictly within this long of the last-alive time resumes the same session; otherwise it salvages and says STOPPED. |
| Alive refresh | `RecordingCoordinator.aliveRefreshInterval` | `60` s | The sentinel's `lastAliveAt` is refreshed this often while recording, and at every rotation. |
| Hand-over cooldown | `LaunchAgentHealth.handOverCooldown` | `30` s | Minimum time between two crash-protection hand-overs; persisted in `UserDefaults`. |
| Hand-over attempts | `LaunchAgentHealth.maxHandOverAttempts` | `3` | Failed kickstarts per process before the row says crash protection is off. |
| Window deferral | `LaunchAgentHealth.windowDeferralLimit` | `15` min | Open Parley windows defer the hand-over at most this long while idle; after that the row says why. |
| Lock wait | `SingleInstancePolicy.lockWaitTimeout` | `10` s | launchd's own copy waits this long for the single-instance lock during a hand-over, then exits 0. |
| Quit stop bound | `TerminationPolicy.userQuitBound` | `30` s | Parley's own Quit (confirmed) stops the recording within this bound before the app ends. |
| Termination stop bound | `TerminationPolicy.terminationBound` | `5` s | A logout, shutdown, restart or outside quit stops a recording within this bound; the next launch salvages. |
| Disk headroom | `DiskSpaceCheck.headroomBytes` | `200 MB` | Start is refused below 2 chunks + this. A chunk is `chunk_duration_minutes × 60 × 2 × 96 000` bytes. `diskLow` is raised below 1 chunk at a rotation and cleared at 2. |
| Folder read bound | `SessionEvidence.folderDeadlineSeconds` | `5` | Bound on the record's reads of a recording folder at finalize. |
| Chunk processing bound | `RecordingCoordinator.chunkProcessingBound` | the audio still being processed, at least `300` s (`chunkProcessingFloor`) | How long a Stop or a salvage waits for the chunks still being transcribed (#226): the time from when the oldest unfinished chunk began recording until now, never under the floor. Past it the session is kept pending ("Parley will finish it when the folder answers"), its chunks go on being processed, and it is finished once they end, or at the next launch. Not a config key. |
| Last-chunk seal wait | `RecordingCoordinator.sealWait` | stable `1` s, looked at every `200` ms, at most `3` s | Before a live chunk is re-ingested after a stop the helper did not answer (or a crash), its files must keep their size this long (#232). When the wait runs out the chunk is processed as it is, and the message says the last chunk could not be checked. Not a config key. |

### Record

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Coverage deficit | `TrackAccounting.minimumDeficitSeconds` / `deficitRatio` | `15` s and `0.10` | A side is `compromised` when its deficit (expected − delivered seconds) is at least 15 s AND at least 10 % of expected. |
| Never delivered | `TrackAccounting.status` | expected `≥ 1` s, delivered `0` | On both tracks, checked before the content-anomaly rule. |
| Healed rate drift | `RateDriftWindow.healedBoundSeconds` | `15` s (= `minimumDeficitSeconds`) | A remote side whose only content anomalies are rate drifts that healed or that the capture stop ended (#333), with no more than this many seconds of wrong-rate audio summed over them (each from its earliest onset to its remediation rebuild's first frames, or to the helper's own `captureStop` when no rebuild had delivered by then) is `degraded`, not `compromised` (#308). The same 15 s the record already tolerates as a shortfall. A drift with an unknown onset, nothing in the record to end it, or a longer window keeps the side `compromised`; the anomaly is counted either way. The windows after the remote side's last speech (`after_last_speech: true`) are left out of the sum while they total no more than the bound themselves: they touched no speech. Not a config key. |
| Drift after the last speech | `RateDriftWindow.afterSpeechMarginSeconds` | `1` s | A drift that ended (healed by its rebuild, or cut short by the capture stop) is recorded, not announced, when its window starts more than this PLUS the first-frame latency (earliest `firstFrames` of either track − `captureStart`: transcript times read early by that much) after the end of the remote side's last transcript segment (`after_last_speech: true`, #333): no summary line or banner, and it leaves the completion notice, once every drift on the side is. Judged only within one helper session (one `captureStart`, one tallied helper, no recovery, no capture gap) whose record holds a `firstFrames`. Not a config key. |
| Unproven silence | `TrackAccounting.uncertainSilenceSeconds` / `isSignificant` | `15` s and `0.10` (the coverage-deficit bar) | The remote side reads "uncertain" when its `exact_zero_unproven_seconds` are at least 15 s AND at least 10 % of the delivered seconds (#333): in the summary whatever its status, and for a `healthy` or `degraded` side in the completion notice too ("remote audio uncertain"), by the same function. Not for a `healthy` side that was all silence (the neutral muted-remote line). A record without the field is judged on `exact_zero_seconds`, and then only on a `compromised` side and only in the summary, as before. Not a config key. |
| Drift pause | `RateDriftMonitor.gapBufferMultiple` / `minimumGapSeconds` / `maximumGapSeconds` | `8` buffer durations, held between `0.05` s and `0.125` s (`(1 − 0.95) × 5 s ÷ 2`) | Host time no delivered frame accounts for, over one callback, beyond which the IO paused (nothing playing, gotchas 78 / 123): the measurement window starts again there instead of judging the pause as a drift, and the pause is reported (`.paused`, counted in `io_pause_count` / `io_pause_seconds`). Up to 750 frames a buffer at 48 kHz a device delivering down to 1/9 of its declared rate stays under it and is still a drift; at 4096 frames, down to 0.41. Not a config key. |
| Unexplained pause | `TapIOPauses.unexplainedMinimumSeconds` / `maxEvents` | `1` s, `10` events a session | A tap IO pause that the watchdog's idle readings (`OutputIdleLatch`: k closed 1 Hz readings bound the idle under (k + 1) × 1.1 s) and no sleep leave this long unexplained is raised as `tapIOPause`; every pause is counted (gotcha 123). Not a config key. |
| Idle pad budget | `PadRatioMonitor` with `TimelinePad.capSeconds` | `60` s an append | Padding that is not a deficit, forgiven across the padder's catch-up: the whole gap before a track's first delivered frame, and what the idle readings saw of a stretch with nothing playing, never more than the gap still to pad (gotcha 125). Not a config key. |
| Layout rebuilds | `TapInputLayout.maxLayoutRebuilds` | `2` per session | An aggregate whose IO cycles bring more input buffers than the tap's stream fills is not read, reported (`tapStreamLayout`) and rebuilt, at most this often a session (gotcha 124). Not a config key. |
| Drift onset bound | `RateDriftMonitor.onsetWithinSeconds` | judged window + up to `tolerance ÷ abs(1 − ratio)` of the window before it | How long before a `rateDrift` the drift can have begun, at the earliest; sent as `onset_within_seconds`. For the #308 case (44042 of 48000 Hz) about 5 s + 3 s. After a pause it reaches back to the pause only. |
| Merge gap fill | `AudioConcatenator.gapThresholdSeconds` | `1` s | A wall-clock gap between chunks longer than this is filled with silence in the merged `.m4a`. |
| Merge bound | `AudioConcatenator.maxInsertedSilenceSeconds` | `12` h | More inserted silence than this (one gap or all together) means the timing is wrong: the merge is skipped (`merge_skipped_implausible_timing`) and each chunk's audio is listed. |

---

## Imported files

"Transcribe a File…" (`RecordingCoordinator+Import.swift`, `ImportPlan.swift`). None is a config key.

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Longest import | `ImportLimits.maxImportHours` | `3` h | A longer file is refused before any work starts, with a message naming the limit; a file whose length is not known up front is stopped at the limit during its decode (`tooLong`). An import runs through the pipeline as one run and its memory grows with the file (about 1 GB per hour of audio); a chunked import would lift the limit. A WAV that holds less (a stream above 48 kHz) lowers it further (`ImportLimits.maxSeconds`). |
| Disk needed | `ImportLimits.bytesNeeded` | streams (16-bit mono) + 256 kbit/s archive + `DiskSpaceCheck.headroomBytes` | Less free space where recordings are kept refuses the import before it writes anything (`notEnoughSpace`). |
| Probe bound | `RecordingCoordinator.importProbeBound` | `30` s | Reading the file's tracks and length; past it the file is said not to answer (`notAnswering`). |
| Stall bound | `RecordingCoordinator.importStallBound` | `30` s of awake time | The decode with no buffer for this long is abandoned as not answering, and its work files removed. |
| Stop bound | `RecordingCoordinator.importStopBound` | `3` s | How long a Record, a Quit or an outside quit waits for a stopped import to clean up before going on. |

---

## Speaker Reconciliation

Speaker reconciliation is performed by `SpeakerReconciler` in `TranscriberCore/SpeakerReconciler.swift`. The cosine similarity threshold is **hardcoded at 0.65** and is not configurable via `config.json`.

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Cosine similarity threshold | `SpeakerReconciler.reconcile(threshold:)` default | `0.65` | Minimum cosine similarity between per-chunk speaker embeddings required to map a local speaker to an existing global speaker ID. Below this threshold, the speaker is assigned a new global ID (`spk_N`). |
| EMA update alpha | Hardcoded in `SpeakerReconciler` | `0.9` | Exponential moving average weight applied to existing reference embeddings when a match is confirmed. `newRef = 0.9 * oldRef + 0.1 * chunkEmb`. |

---

## Library Index

The search index over the recordings folder (#152, docs/pipeline.md "The library index"). No config key: every value is a constant.

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Schema version | `LibraryDatabase.schemaVersion` | `2` (2: the `screenshots` and `marks` tables, #209) | `PRAGMA user_version` of `library-index.sqlite`. Another value rebuilds the tables inside the file (the writer); a reader refuses a newer one ("from a newer Parley") and an older one. Bump when a table changes. |
| Rules version | `MeetingRecord.rulesVersion` | `2` (2: screenshots and marks placed on lines, #209) | Stored per meeting. A row read under another value is read again on the next pass. Bump when anything `MeetingRecord.make` derives changes. |
| Lines per meeting | `LibraryDatabase.lineLimit` | `1,000,000` | A line's rowid is `meeting id × this + its ordinal`. A transcript with more lines is indexed up to it and listed as partly read. |
| Busy timeout | `LibraryDatabase.busyTimeoutMilliseconds` | `2000` ms | How long a connection waits for another's write lock. |
| Journal | `LibraryDatabase` | WAL, `synchronous=NORMAL` | A reader never blocks on the writer. The file is a cache: a power cut can lose the last writes, never the record. |
| Tokenizer | `LibraryDatabase.tokenizer` | `unicode61 remove_diacritics 2`, `prefix='2 3'` | Case- and accent-insensitive words, no stemming. Needs SQLite 3.27+. |
| List deadline | `LibraryFolderReads.listDeadlineSeconds` | `10` s | Bound on listing the recordings folder or one day folder. Past it the pass ends as `unreachable` and nothing is removed. |
| Parse deadline | `LibraryFolderReads.parseDeadlineSeconds` | `10` s | Bound on reading and parsing one transcript. |
| Largest transcript | `LibraryFolderReads.maximumTranscriptBytes` | `256 MB` | A larger `.json` is never read into memory: listed as unreadable. |
| Search bound | `LibraryDatabase.searchDeadlineSeconds` | `3` s | One search is cut off past this (SQLite's progress handler, asked every `boundCheckSteps` = 1000 steps) and throws `MeetingLibraryError.searchTookTooLong`: no answer, never part of one. |
| Shortest prefix | `LibrarySearchQuery.minimumPrefixLength` | `2` | `ab*` is a prefix, `a*` is the word `a`: the index holds prefixes of two and three letters, and a one-letter prefix would walk every word that starts with it. Search-as-you-type follows the same rule. |
| Hit scan | `LibraryDatabase.hitScanLimit` | `5000` | Matching lines of one meeting ranked per query unit when choosing the hits to show. |
| Ranking | `LibraryDatabase.search` | `8·name + 4·people + 3·summary + min(3, ln(1 + lines))` | Units of the query found in each place; ties newest first. |
| Folder watcher latency | `LibraryFolderWatcher.latencySeconds` | `3` s | FSEvents on the recordings folder: changes within this window arrive as one batch, then one pass over the day folders named. Runs only while Parley is idle (never while it records, starts a recording or transcribes) and never on the index's own folder. |

The Meetings window (#152), also constants:

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Page | `LibraryModel.pageSize` | `100` | Rows read from the index at a time; the next page when the last row shows. |
| Search delay | `LibraryModel.searchDelay` | `150` ms | The pause in typing before a search runs; the word being typed is a prefix. |
| Search results | `LibraryModel.searchLimit` / `hitsPerMeeting` | `50` / `3` | Meetings a search lists, and matching lines shown under each. A full page says there may be more. |
| Build progress | `LibraryModel.buildingRefresh` | `1` s | Only while an index pass is running and the index is building (or not created yet), the window is open and Parley is idle: how often the window reads the index's progress again. The poll ends with the pass, however it ended. Nothing runs otherwise. |
| Detail deadline | `MeetingDetailReader.deadlineSeconds` | `10` s | Bound on reading one transcript and its summary, on looking at the recordings folder, and on the audio lengths a playback needs. Past it the window says the folder is not answering. |

## Speaker memory (#68)

Recognising people the user has named before, from an encrypted voice print of each (docs/specs/speaker-memory.md). **PRs A, B, C1 and C2:** the store, the matcher, the print extractor and these keys; the rename dialog's check and Save (suggestions, Not <name>, This is me), the opt-in asked once, and Settings → Transcription → Voices (the toggle, the people, Forget, the back-fill). Every threshold is **provisional** until `SpeakerMemoryPolicy.calibration` is set; until then the matcher cannot return "recognised" at all, only suggestions. The calibration has been measured (docs/benchmarks/2026-12-speaker-memory-calibration.md: recognise `0.68`, suggest `0.48`, one recording) and is **not pinned**, because two of the spec's gates are not met: the consistency value did not tell a two-voice row from a one-voice row, and scores from the pipeline's own rows agreed with the clean-row scores within 0.02 in 25 of 100 trials. The report leaves both to the owner.

| Parameter | Config Key | Default | Description |
|-----------|-----------|---------|-------------|
| Speaker memory | `speaker_memory` | `"off"` | `"on"` keeps a voice print of each person the user names and checks later recordings against them. An unknown value reads as `"off"`. Opt-in: the first Save of a real name in the rename dialog asks once, ever (`Not Now` is never asked again; UserDefaults `speaker_memory_consent_asked`); the toggle is in Settings → Transcription → Voices. |
| When to apply | `speaker_memory_apply` | `"on_save"` | `"on_save"`: recognised names are pre-filled in the rename dialog and written only when the user saves. `"at_finish"` is reserved for a later PR (naming at the end of a recording): read and written back, ignored until then. An unknown value reads as `"on_save"`. |
| Recognise threshold | `speaker_memory_auto_threshold` | calibrated (provisional `0.70`) | Cosine between a row's print and the mean of a person's prints at or above which the row can be recognised (every rule of spec §3 must also hold). Never more than `0.05` below the calibrated value; a lower value is clamped. |
| Suggest threshold | `speaker_memory_suggest_threshold` | calibrated (provisional `0.50`) | Score at or above which a person is offered as "Sounds like:". Clamped to `0.30` … the recognise threshold. |
| Margin | `speaker_memory_margin` | `0.10` | The best person must beat the runner-up by this to be recognised; the runner-up counts people the row cannot be offered (Me on the remote channel, someone heard on the remote channel on the mic). Clamped to `0.10`–1. |
| Days an unnamed voice print is kept | `speaker_memory_pending_days` | `30` | With speaker memory on, a recording's voice prints are made while it is processed and kept in the encrypted store, unnamed, until the user names their speakers. An unnamed print older than this many days is dropped: never read again, and removed from the file at the next change and at every launch — also with speaker memory off. Clamped to `1` … `365`; at most 2,000 unnamed prints are kept, the oldest dropped first. No Settings control. |
| Recordings before recognising | `speaker_memory_auto_min_recordings` | calibrated (provisional `1`) | Confirmed recordings a person needs before being recognised rather than suggested. Never below the calibrated value. |

A non-finite override is ignored. A key whose value was clamped or ignored is logged once when the config is read.

Fixed constants (`SpeakerMemoryPolicy`, not config keys):

| Constant | Value | Meaning |
|----------|-------|---------|
| `provisionalConsistency` | `0.50` | A print whose span vectors average a lower cosine to it is never learned, never recognised. Measured: no clean print and no two-voice row falls under it (clean prints start at 0.63, two-voice rows at 0.53), so today it refuses nothing. |
| `minimumSecondsToSuggest` / `…ToRecognise` / `…ToLearn` | `10` / `20` / `20` s | Clean speech a row needs to be suggested, recognised, or learned. |
| `maxPrintsPerPerson` | `8` | Past it, the oldest print of the new print's channel goes, never a channel's last. A print from a new model identity replaces the old model's prints. |
| `maxPeople` | `500` | A new person past it is refused and reported; nobody is dropped. |
| `maxSuggestions` | `3` | Name buttons per "Sounds like:" row. |
| `SpeakerRecognizer.checkSeconds` | `30` s | Bound on the rename dialog's check of the voices Parley knows (reading the recording's prints and everyone saved, then matching). Past it the dialog says "Known voices weren't checked (it took too long)." and is usable throughout. |
| `SpeakerEnrolment.extractionSeconds` | `300` s | Bound on a Save's reading of named rows from the archive (a recording made with speaker memory off, or whose unnamed prints ran out): cancelled at it, the names stay saved. Only while Parley neither records nor transcribes. |
| `VoicesSettingsModel.readSeconds` | `10` s | Bound on Settings → Voices reading the store (and the voice model's identity). Past it Settings says the saved voices did not answer; a Forget or a rename is never cancelled. |

How a print is made (`SpeakerPrintExtractor`, recipe 1; not config keys). A change to any of these is a new recipe (`recipeVersion`), and prints of another recipe are never compared:

| Constant | Value | Meaning |
|----------|-------|---------|
| `minimumLineSeconds` | `2.0` s | A transcript line shorter than this gives no audio to a print. |
| `edgeTrimSeconds` | `0.15` s | Cut from each end of a line: a boundary is where the neighbouring voice is. |
| `maximumSeconds` | `60` s | Speech a print is pooled from, at most: the row's lines, longest first. A line another speaker of the same channel talks over (by more than 0.3 s) is never taken, even when that leaves the print short or leaves none. |
| `maximumSpanSeconds` | `10` s | The longest stretch embedded as one vector; a longer line is cut into equal pieces. A print from a single span has `consistency` 0 and is never learned. |

Only unflagged lines count, a mic line only where it overlaps no unflagged line of the other side, and never an echo voice or an "Unknown" row. Under 10 s of such speech: no print (`too_little_speech`). The embedding model is the offline diarizer's (WeSpeaker, 256 numbers per span), identified by its pinned revision and the SHA-256 of its two model folders; no extra download.

The store is `~/Library/Application Support/Parley/voices/voiceprints.bin` (`voiceprints.debug.bin` in a debug build): AES-GCM, key in the Keychain (service `eu.fmasi.parley.voiceprints`, `.debug` appended in a debug build), mode 0600 in a 0700 folder excluded from backups, changed under an `flock` on `.voiceprints.bin.lock`. A voice print is never written anywhere else.

---

## Token Ratio Cache

The file `~/Library/Application Support/Parley/token-ratios.json` caches measured chars-per-token ratios for each LLM model used with the summary feature. It is managed automatically by `TokenRatioCache` and does not need manual editing.

**File format** — a JSON object keyed by model name:
```json
{
  "llama-3-8b-instruct": { "ratio": 3.72, "isSeed": false },
  "gpt-4o":              { "ratio": 3.15, "isSeed": true  }
}
```

| Field | Type | Description |
|-------|------|-------------|
| `ratio` | `Double` | Chars-per-token ratio for this model. Used to estimate how much transcript fits in the context window. Default fallback is `3.0` when no entry exists. |
| `isSeed` | `Bool` | `true` when the ratio came from a small calibration probe (rough estimate). `false` when measured from a real transcript (accurate). Subsequent real measurements refine via EMA (`0.3 * new + 0.7 * existing`). |

**Lifecycle:**
1. On first summary request for a model, `TokenRatioCache` sends a small calibration probe to the LM Studio API and stores a seed ratio.
2. After each real summary, the actual token count from the API response refines the ratio (first real measurement replaces seed; subsequent ones blend via EMA).
3. On a context overflow error, `setRatio` force-updates the ratio from the exact token count returned in the error, bypassing EMA.
4. Legacy entries written as plain `[String: Double]` (without `isSeed`) are migrated in-place and treated as seeds on first read.

---

## Screenshots (#209)

Screenshots taken during a recording (docs/specs/meeting-screenshots.md). On by default; Screen Recording is optional
for them (mandatory only for the legacy `sck` audio source) and never requested unless Parley is idle.

| Parameter | Config key | Default | Description |
|-----------|-----------|---------|-------------|
| Feature | `screenshots` | `on` | `off` turns it off; anything else (absent, unknown, another type) reads as `on`. Off: no shortcut is registered, the menu row is hidden, every press answers `feature_off`. |
| Shortcut | `screenshot_shortcut` | `ctrl+opt+cmd+s` | Modifiers then a letter or digit, `+`-separated, any order (`ctrl`/`control`, `opt`/`option`/`alt`, `shift`, `cmd`/`command`). Registered (Carbon `RegisterEventHotKey`) only while recording. A value that cannot be read, has no ⌘ or ⌃, is ⌘⇧3–6, or is a reserved ⌘ letter falls back to the default. |
| Long edge | `screenshot_max_long_edge` | `2560` px | Stored image's long side; clamped 1280…5120. |
| Quality | `screenshot_quality` | `0.55` | HEIC quality; clamped 0.3…0.9. |
| Cap | `screenshot_max_per_recording` | `500` | Presses past it answer `at_cap` (recorded). At least 1. |
| After-call offer | `screenshot_permission_offered` | `false` | Set once the one after-call "Allow Screen Recording?" offer was shown (it is never shown again). |
| Debounce | `ScreenshotPolicy.debounceSeconds` | `1` s | A press within it of the last answers `too_soon` (not recorded). Marks share it, per kind. |
| Refusal lines | `ScreenshotTaker.refusalWindowSeconds` | `60` s | Presses refused for one reason are journaled once a minute: the first, then one line with `count` for the rest of that minute (at the next one after it, or at the recording's end). The record and the notice count every press. |
| Start/stop debounce | `ParleyScriptDecisions.startStopDebounceSeconds` | `3` s | An Apple Event start or stop within it of the last start or stop answers `too_soon`. |
| Command bound | `ParleyScriptDecisions.commandTimeoutSeconds` | `10` s | An Apple Event still running then answers the `get status` word of that moment (`atDeadline`); the command runs on to its end. |
| Agent image | `ScreenshotEncoder.agentMaxLongEdge`, `agentQuality` | `1568` px, `0.7` | `get_screenshots` re-encodes each image as JPEG at this size, without metadata. |
| Agent answer caps | `MCPScreenshotReads.maxImagesPerAnswer`, `maxImageBytesPerAnswer`, `maxFileBytes` | 4, 1.5 MB, 32 MB | Per `get_screenshots` answer; an image over the byte cap is re-encoded once at 1024 px / 0.5, else cut `too_large`; a stored file over 32 MB is not read. |
| File reads | `MCPScreenshotReads.readSeconds` | `10` s | Bound on reading one image (agent and Meetings window), each on a reader of its own. |

---

## MCP Server (`Parley mcp`, #152)

Hardcoded limits of the agent server. Not config keys: the only switch is `agent_access` (System, above).

| Parameter | Location | Value | Description |
|-----------|----------|-------|-------------|
| Request cap | `MCPLineFramer.defaultMaxLineBytes`, `MCPServer.maxRequestBytes` | 1 MB | A longer line is answered `-32600` once and dropped up to its newline, never held in memory. |
| Text body cap | `MCPTools.maxBodyBytes` | 200 KB | A transcript or summary page larger than this (fence included) ends at the last line that fits, with `next_from_line` (both take `from_line`); a single line longer than a page is returned cut at a character, marked, and listed in `cut_lines`. Search hits over a page leave whole meetings out from the end (`truncated`, `hits_left_out`), never one cut in the middle. |
| Search hit line | `MCPTools.searchLineMaxBytes` | 4 KB | A longer hit line is cut and marked in a search (the whole line is one `get_transcript` away), so one meeting's hits always fit a page. |
| Request encoding | `MCPServer.handle` | UTF-8, no NUL | Anything else (UTF-16, UTF-32, invalid UTF-8) is `-32700`, before the nesting count. |
| Nesting cap | `MCPServer.maxNestingDepth` | 64 | Objects and arrays nested deeper are answered `-32600` before parsing (JSONSerialization recurses per level and overflows its stack at a few hundred). |
| Read-ahead | `MCPCommand.maxQueuedLines` | 16 lines | How far the stdin reader may run ahead of the answers; past it the pipe fills and the client waits. |
| Protocol revisions | `MCPServer.supportedVersions` | `2026-07-28`, `2025-11-25`, `2025-06-18`, `2025-03-26`, `2024-11-05` | The first is stateless (`_meta` on every request); the rest open with `initialize`, and an unknown version there is answered with `2025-11-25`. |
| Tool list cache hint | `MCPServer.cacheTTLMilliseconds` | 3,600,000 ms, `public` | `ttlMs` / `cacheScope` on `server/discover` and a 2026-07-28 `tools/list`: the list never changes while the binary runs. |
| `search_meetings` | `MCPTools.definitions` | query 1–500 chars; `limit` 1–25 (10); `hits_per_meeting` 1–10 (3); `sort` `relevance` / `date` | Plus `person`, `after`, `before`. |
| `list_meetings` | `MCPTools.definitions` | `limit` 1–100 (20), `offset` ≥ 0 | Plus `person`, `after`, `before`. |
| `get_transcript` | `MCPTools.definitions` | `from_line` ≥ 0 (0), `max_lines` 1–1000 (300), `start_seconds` / `end_seconds` ≥ 0 | |
| `list_people` | `MCPTools.definitions` | `limit` 1–200 (50) | |
| `look_at` line numbers | `MCPTools.maxPointedLines` | 40 per kind | The lines with a screenshot or a marked moment that `get_meeting` and a transcript's first page name; the rest are "and N more" (each has its marker line in the transcript). |
| Dates | `Arguments.parseDate` | `yyyy-MM-dd` (its first moment, this Mac's time zone) or ISO 8601 with a zone | `after` inclusive, `before` exclusive; a day that does not exist is refused. |
| Config read cap | `AgentAccessGate.maxConfigBytes` | 1 MB | A larger config.json is not read: access is off. |
| Access log | `AgentAccessLog` | `~/Library/Application Support/Parley/agent-access.jsonl`, 0600 | One JSON line per read (`at`, `client`, `protocol`, `tool`, `kind`, `meetings`, `lines`, `hits`; never the query or text), written before the answer, `fsync`ed for content. Not rotated. |
| Client name | `AgentAccessEntry.Client.maxLength` | 64 characters | As the client reported it, printable characters only. |
| Stamp memory | `AgentAccessStamp.stateFileName` | `~/Library/Application Support/Parley/agent-access-stamps.json`, 0600 | What the app has folded from the access log into the transcripts (`metadata.disclosure.agent_access`). A cache: deleting it makes the next pass fold the log from its first line. |
| Stamp folder reads | `AgentAccessStamper.Environment.seconds` | 10 s | Each folder read or transcript write of a stamp pass; past it the pass ends and what is owed waits for the next one. |
| Access log line | `AgentAccessStamp.maxLineBytes` | 64 KB | A longer line is not one the server wrote: it stamps nothing. |
| Last read | `AgentAccessLog.lastRead(in:tailBytes:)` | the log's last 64 KB | What Settings → Agents reads for "Last read: …". |
