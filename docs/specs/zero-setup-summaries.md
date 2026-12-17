# Summaries with zero setup, and model choice nobody has to think about — build spec

Status: proposal, 2026-12-16. Covers #37 and the parts of #36, #157 and #178 it needs. #38 (templates) is out.
Read first: `AGENTS.md`, `CLAUDE.md`, `docs/pipeline.md` Stage 10, `MeetingSummarizer.swift`, `SetupView.swift`.

## 1. Recommendation

**Option C: Apple's on-device model (FoundationModels) is the zero-setup default; the existing endpoints stay,
unchanged, as "your own model". The bundled model (B) is not built now.**

Why A as the default:

- Nothing to download, configure or ship: no app-size change, licence review or model-update policy.
- macOS loads and owns the model. Parley's footprint after ASR and diarization should not grow (PR 2 measures it).
- Airgap by construction: `SystemLanguageModel` is on-device, and Parley never triggers its download (macOS
  fetches it when the user turns Apple Intelligence on).
- Apple Intelligence runs on Apple silicon Macs from the M1, so the M1 Air 16 GB target is covered.

Why not B now: a 2–4 GB model would sit in Parley's process right after transcription (1.4 GB peak per chunk),
the moment #178 measured as the worst for contention; MLX Swift's Metal shaders are not built by plain
`swift build`, llama.cpp is a vendored binary framework; and its only gain is macOS 15 and Macs with Apple
Intelligence off. The seam (`OnDeviceNotesModel`) and the model catalog (§4.2) are where B would plug in later.

What A costs: a small context window, so map-reduce is mandatory; a small model, so output is validated in
code and measured (§7) before it becomes the default.

### What the SDK offers (verified)

From `FoundationModels.swiftinterface` and its doc comments (macOS 27 SDK), typechecked at a macOS 15 target,
probed on this Mac (macOS 27.2.1). Not checked against CI's Xcode 26.6 SDK: use only the 26.0 symbols below.

| Fact | Detail |
|---|---|
| Availability | `SystemLanguageModel.default.availability`: `.available` / `.unavailable(.deviceNotEligible, .appleIntelligenceNotEnabled, .modelNotReady)`. macOS 26.0. |
| Context window | `contextSize`, back-deployed: the SDK's fallback returns **4096** on macOS 26.0–26.3, the OS answers from 26.4. **8192 measured on 27.2.1.** Read it at run time. |
| Token counting | `tokenCount(for:)` only from **macOS 26.4**. Measured 3.36 chars per token on transcript-like English. |
| Guided generation | `@Generable`, `@Guide(description:, .maximumCount(n))`, `respond(to:generating:includeSchemaInPrompt:options:)`, 26.0. Nested types, optionals, `[Int]` typecheck. The macro plugin ships with Xcode. |
| Guardrails | `guardrails: .permissiveContentTransformations` relaxes them **for `String` output only**. Guided generation always uses the default guardrails and throws. |
| Errors | macOS 26 throws `LanguageModelSession.GenerationError` (`exceededContextWindowSize`, `guardrailViolation`, `refusal`, `decodingFailure`, `rateLimited`, `assetsUnavailable`, `unsupportedLanguageOrLocale`, `concurrentRequests`). macOS 27 replaces it with `LanguageModelError` / `SystemLanguageModel.Error`, **absent from the 26 SDK**. |
| Rate limit | `rateLimited` "will only happen if your app is running in the background". Parley is a menu-bar app. Apple's advice: the non-streaming `respond`. |
| Languages | `supportsLocale(_:)`. Probe: da, de, en, es, fr, it, ja, ko, nb, nl, pt, sv, tr, vi, zh. Fewer than Parakeet transcribes. |
| Usage | A session keeps every prompt and reply in its context: one fresh `LanguageModelSession` per call. `GenerationOptions(temperature:maximumResponseTokens:)` compiles on both SDKs; `sampling:` is deprecated in 27, `samplingMode:` missing from 26. |
| Off-device classes | macOS 27 adds `PrivateCloudComputeLanguageModel` (Apple's servers) and `LanguageModelFeedback` (sends data to Apple). **Parley never references either** (source-scan test, §5). |

## 2. What the user sees

### 2.1 Setup: one "AI models" step

Setup's "Transcription" card becomes "AI models": one row per model class, Transcription then Summary.

```
AI models
 Transcription   Turns speech into text and tells speakers apart.     [ Download · ~500 MB ]
   Model: Parakeet · Change…
 Summary         Writes a summary, decisions and action items.        ✓ Ready · no download
   Model: Apple Intelligence · Change…
```

- **One button per row, sized for this Mac**: the Recommended model of that class (§4.2), with its size.
- **Row states**, the same for every class: `Download · ~N` → a progress bar with percent (a spinner where the
  downloader reports no fraction) → "Preparing… one-time setup for this Mac, about a minute" → "✓ Ready".
  Preparing runs each model once, so the Core ML / Neural Engine compile is paid here, not in the first meeting.
- **Failure is per row**: "Download failed: <reason>. [Retry]". The other row carries on.
- **Not enough disk** is said before the click ("Needs about 1.5 GB free; this Mac has 0.3 GB") and disables
  the button until there is room.
- **Rows download at once** and keep going if the window is closed; the menu shows "Downloading models… 42 %".
  A download is staged and swapped in only when complete (`ModelRedownload`): never half a model.
- **Continue** needs Transcription ready, as today. The Summary row never gates it. Under a Summary row that
  is not ready: "You can skip this. Meetings are still recorded and transcribed; summaries stay off until a
  summary model is set up here or in Settings."

**The Summary row with Apple Intelligence** has no Download button: Parley cannot and must not download it.

| State | Row reads |
|---|---|
| available | "✓ Ready · no download. Uses the model macOS already has. Nothing leaves this Mac." |
| modelNotReady | "macOS is still preparing Apple Intelligence. Summaries start when it is ready." |
| appleIntelligenceNotEnabled | "Apple Intelligence is turned off. [Open System Settings]" + the skip line. |
| deviceNotEligible / macOS 15 | "Not available on this Mac. Change… to use your own model." + the skip line. |

A summary model that needs a download (B, later) would show the same button and states as Transcription.

**Change…** opens the chooser for that class: every catalog model in fixed order, one "Recommended" badge, and
the same five trait lines per model in the same order: Accuracy, Speed, Languages, Memory, Disk (for Apple
Intelligence: "good for summaries, decisions and action items", "a few minutes per hour of meeting", the
model's own language list, "managed by macOS", "no download"). A model this Mac cannot run is listed greyed
with the reason, never hidden: Apple Speech reads "Not usable in Parley yet."

### 2.2 After a meeting

The order is unchanged: transcript, rename dialog, then the summary in the background. `<session>-summary.md`
appears beside the transcript, and the menu gains "Open Summary" for the last recording. The first on-device
summary posts one notice: "Your meeting summary is ready" / "Written on this Mac. Open it from the Parley menu."
Every decision, action item and open question ends with the time of the line it came from; one the model could
not tie to a line is not listed.

```
> ⚠️ This summary covers only what was captured: …     (existing capture banner, unchanged, always first)
> ⚠️ Part of this meeting could not be summarised: 00:20:10–00:31:45.     (only when partial)
# Vendor contract and launch date                       (suggested title; omitted when none)
*Summary written on this Mac (Apple Intelligence) · 48 min · Alice, Bob, Carol*
### Summary / ### Decisions / ### Action Items / ### Discussion / ### Open Questions     (today's order)
- **Decision:** Launch moves to the second week of March (Alice, Bob) [00:12:40]
- [ ] **Bob** to send the signed vendor contract — by Friday [00:31:05]
---
*Source transcript: `143000-vendor contract and launch date.json`*
```

**Naming.** When the recording has no name, or only the one-click default "<App> call", and the user did not
name it in the rename dialog, the suggested title becomes its name through `SessionRenamer`. Notice: "Summary
ready" / "Named “Vendor contract and launch date”. Change it in Rename Speakers…". A name from the user or the
calendar is never replaced.

### 2.3 Settings

- **Summary tab**: today's toggle "Summarize After Transcription", then "Model: Apple Intelligence · Ready ·
  Manage Models…" (or the state from §2.1) and the toggle "Name unnamed recordings from the summary" (on). With
  "Your own model" in use, today's Provider and Context sections show below, unchanged.
- **Transcription tab**: the engine picker becomes "Model: Parakeet · Manage Models…". Model Updates stays.
- **Manage Models sheet**: both classes, each model with its badge, trait lines, size and one action:
  `Download · ~N` / `Use` / `In use ✓` / `Delete (frees about N GB)`. Download starts at the click and reuses
  the row states of §2.1. `Use` is applied by the tab's Save, after the existing engine preflight, and says
  "Applies from your next recording"; a recording in progress finishes with the models it started with.
  `Delete` asks first. Deleting the model in use names the consequence: another downloaded model of that class
  takes over if there is one; otherwise "Recordings will be kept but not transcribed until a model is
  downloaded", and the next launch opens the AI models step (today's rule). Delete is refused while Parley
  records, transcribes or re-detects. A model macOS owns shows "Managed by macOS" and no Delete.

### 2.4 Existing installs: never switched silently

Nothing changes on update: a configured endpoint keeps running, summaries that were off stay off, the engine
stays. Once per catalog revision, after a transcript is written, the menu shows: "New models available.
Summaries can now be written on this Mac with Apple Intelligence, with no download." [Review…] [Not Now].
Review opens Manage Models. Only `Use` plus Save changes anything; either button ends the prompt. It shows only
when a Recommended model this Mac can run is not the one in use.

### 2.5 Failure copy (notification title / body; every body ends "The transcript is safe.")

- "Summary incomplete" / "12 of 48 minutes could not be summarised on this Mac."
- "Summary Failed" / one of: "Apple Intelligence cannot summarise Polish yet. Use your own model in Settings ›
  Summary." · "Apple Intelligence declined to summarise this meeting." · "Apple Intelligence was not ready."
- "Summaries are paused" / the row text of §2.1, once per reason, not per meeting.

## 3. Config

Three new top-level keys. The `summary` block keeps its shape: a new provider value inside it would make an
older build fail to decode the whole config and fall back to defaults.

| Key | Values | Default | Meaning |
|---|---|---|---|
| `summary_model` | `"apple_intelligence"`, `"own_endpoint"`, `"off"`, absent | absent | The catalog id in use. Absent = an install from before this: the `summary` block alone decides, as today. Unknown reads as `off`. |
| `summary_names_recordings` | `"on"`, `"off"` | `on` | Apply the suggested title to an unnamed recording. Unknown reads as `off`. |
| `models_prompt_seen` | integer | `0` | The catalog revision whose "New models available" prompt was answered. |

`SummaryRoute.resolve(config)` (pure) is the only place that decides: absent key → `summary.enabled` with an
endpoint → `.endpoint`, else `.off`; `own_endpoint` → the same test; `apple_intelligence` → `.onDevice`; `off`
→ `.off`. Nothing switches route at run time: a failed endpoint never falls back to the on-device model or the
reverse (#178's rule; the two write different artifacts). Choosing Apple Intelligence also saves
`summary.enabled = false` and keeps the endpoint and model, so a downgraded build cannot resume sending
transcripts to an endpoint the user moved away from. The transcription selection stays `engine`.

## 4. Design

### 4.1 Files

New in `TranscriberCore/`, pure unless noted: `SummaryRoute.swift`, `SuggestedTitlePolicy.swift` (§4.5),
`PendingSummaries.swift` (§4.6, PR 4), `TranscriptChunker.swift`, `MapReduceSummarizer.swift`,
`MeetingNotesRenderer.swift`, `OnDeviceSummaryProvider.swift` (conforms to today's `SummaryProvider`), the four
model files of §4.2, and the seam, which imports no FoundationModels:

```swift
public protocol OnDeviceNotesModel: Sendable {               // OnDeviceNotesModel.swift
    var availability: OnDeviceModelAvailability { get }      // .available / .unavailable(reason) / .needsNewerOS
    var contextTokens: Int { get }
    func supports(_ language: Locale.Language) -> Bool
    func countTokens(_ text: String) async -> Int?           // nil where the OS cannot count (before 26.4)
    func extract(_ request: NotesRequest) async throws -> ChunkNotes        // map, guided
    func extractPlain(_ request: NotesRequest) async throws -> String       // map fallback, String output
    func overview(_ request: NotesRequest) async throws -> MeetingOverview  // reduce, guided
}
```

Beside it, plain `Equatable, Sendable` structs: `ChunkNotes { gist; decisions, openQuestions: [NotesItem];
actions: [ActionItem] }`, `NotesItem { text; people; lines: [Int] }`, `ActionItem { owner?; task; deadline?;
lines }`, `MeetingOverview { title; summary; topics }`; and `OnDeviceModelFailure` (`contextExceeded, guardrail,
refusal, undecodable, rateLimited, assetsUnavailable, unsupportedLanguage, concurrent, other`) with
`isTransient` and `classify(caseName:)`.

`AppleIntelligenceNotesModel.swift` is the only file importing FoundationModels: `@available(macOS 26.0, *)`,
a plain `import` as `SpeechAnalyzerEngine` does, private `@Generable` mirrors, a fresh session per call,
non-streaming `respond`. `GenerationError` cases are matched directly; any other error is classified by its
enum case name through `Mirror`, which covers macOS 27's types without naming them.

Changed: `Config.swift` (keys, hand-written decoder too); `SummaryProvider.swift` (`SummaryResponse.notes`);
`SummaryDisclosure.swift` (`onDevice`); `MeetingSummarizer.swift` (route, `SummaryDestination` in place of the
endpoint string, `SummaryOutcome.succeededPartially` / `.unavailable`, the `metadata.summary` stamp);
`CLIParser`/`CLIHandler` (`summarize --provider on-device`; prints the title, never renames). App: new
`Services/SummaryRunner.swift` (takes over `MenuView.autoSummarize`), `Services/ModelDownloadCenter.swift`,
`Views/AIModelsStep.swift`, `Views/ManageModelsSheet.swift`; `SetupView`, `SettingsView`, `MenuView`,
`RenameWindowController` (reports whether its Save named the session). Untouched: both endpoint providers and
their prompt, `TokenRatioCache`, capture, the recovery sentinel, `SessionRenamer`, `ModelRedownload`.

### 4.2 Model catalog, fit and install

- `ModelCatalog` — a reviewable table like `MeetingApps`: per class, its models in display order, each with
  id, name, download size, `minRAMGB`, `minOS`, `needsAppleIntelligence`, `usableEndToEnd` and five trait
  strings; a `revision` raised when an entry is added. Today: Transcription = Parakeet (with its diarization
  and VAD models: one download, one size), Apple Speech (not usable, #223); Summary = Apple Intelligence, Your
  own model. It replaces `EngineDescriptor`'s copy.
- `ModelFit.evaluate(model, ramBytes, freeDiskBytes, os, appleIntelligence)` → `.recommended`, `.ok`,
  `.notEnoughDisk(needed, free)`, `.cannotRun(reason)`. Exactly one Recommended per class: the first model in
  catalog order that this Mac can run. Disk needed = size + 1 GB, or twice the size + 1 GB for a re-download
  (the staged copy sits beside the old one). Free disk is read off the main actor, on the model cache's volume.
- `ModelInstallState` — a pure reducer per row: `absent → downloading(fraction?) → preparing → ready`,
  `failed(reason)` with Retry, `blocked(.notEnoughDisk)`. Views render it and hold no download state.
- `ModelInstaller` — the seam: `isInstalled`, `sizeOnDisk`, `download(progress:)` (staged, inside
  `FluidAudioRuntime.allowingDownloads`), `prepare()`, `delete()`. The FluidAudio installer wraps today's three
  downloads, weights their progress by size, and prepares by running `EnginePreflight` on the synthetic second
  plus one diarizer and VAD load. Apple Intelligence's installer only reports availability.
- `ModelDownloadCenter` (app, `@MainActor @Observable`, app lifetime, owned by no view) runs installers,
  several at once. A quit cancels; the staged folder is cleared at the next launch.
- "Next recording only": the coordinator takes the selection at a recording's start and passes it to the runner
  for that session. Today `prepareEngine(config:)` re-reads the current config on every call.

### 4.3 Chunking

Input is what the endpoint path gets from `parseTranscript`: visible segments only, speakers as the prompt
shows them. Each becomes `[n] Speaker: text`, `n` counting from 1 over the meeting. No timestamps or source
tags in the prompt (they cost tokens); the renderer turns `n` back into the segment's start time.

- A turn is a run of lines by one speaker. A chunk ends only between turns. No overlap; each map prompt
  carries the previous chunk's one-line gist.
- Budget = `contextTokens − instructions − schema − output reserve (700) − 8 %`: about 2,600 tokens (9
  minutes of talk) at 4096, 6,400 (22 minutes) at 8192.
- Sizing: estimate at 3.0 chars per token (2.5 where `countTokens` is nil), verify with one `countTokens` call
  and drop trailing turns until it fits (3 rounds at most). The first exact count refines the ratio.
- A turn over the budget is split between its lines; a line over it, between sentences.

### 4.4 Map, validate, merge, reduce

**Map**: one guided call per chunk, strictly one at a time. Instructions of about 150 tokens: extract only
what these lines say; a decision is agreed, not proposed; cite line numbers; names exactly as written; empty
lists when there is nothing; answer in the transcript's language. `@Guide` caps: 3 gist points, 8 decisions,
10 actions, 5 questions, 3 lines per item.

**Validate and merge**, in code. Cited lines must lie in that chunk; an item left with none is not listed
and is counted (`uncited_items`). An owner must be one of the meeting's speaker labels, else the item reads
"**Unassigned** to …". Text is one line with a leading `#`, `>` or `-` stripped, so transcript content cannot
forge a section. Lists are concatenated in meeting order; two items whose `EchoTextNormalizer.words` overlap
by 0.8 or more become one with both citations. The model never rewrites a cited item.

**Reduce**: one guided call over the gists and merged item texts (no transcript lines) → title (3–8 words), a
2–3 sentence summary, up to 5 topics. If that input exceeds the budget, gists are reduced in groups first
(depth 2 at most). A one-chunk meeting still runs map then reduce.

### 4.5 Suggested title → session name

`SuggestedTitlePolicy.adopt(currentName:suggested:namedInDialog:transcriptWords:setting:) -> String?`. Eligible
only when the name is empty or exactly "<displayName> call" for an app in `MeetingApps`, the dialog's Save did
not name the session, and the setting is on. Names applied at the finish (#358) are not generic, so the same
rule keeps them. The title is one trimmed line of at most 60 characters; rejected when it is a bare generic
word ("Meeting", "Call") or when fewer than half of its words of 4+ letters occur in the transcript.

`SummaryRunner` applies it after the summary file and the disclosure stamp are written, still inside its
`TranscriptsInUse` mark, off the main actor, counted in `PostRecordingWork`: it asks
`isSessionInFlight(transcript:inUse: TranscriptsInUse())` (its own mark excluded), calls `SessionRenamer.rename`,
then `transcriptRenamed`. A refused rename is not an error: the title stays in the file and in
`metadata.summary.suggested_title`. No change to the recording start or `PendingSessionName`.

### 4.6 Failures and healing (never a silent wrong answer)

In-run ladder, per call:

1. `contextExceeded` → split the chunk between turns and run both halves (2 levels at most).
2. `guardrail`, `refusal`, `undecodable` (an output cut at the token limit lands here) → once more through
   `extractPlain`: permissive guardrails, a fixed line format (`DECISION | text | people | lines`) parsed in
   code. A reply that does not parse, such as a refusal sentence, fails the chunk.
3. `rateLimited`, `concurrent` → wait 5 s, 15 s, 45 s, then the job fails as transient.
4. `assetsUnavailable`, or the model gone mid-run → the job fails as transient.
5. `unsupportedLanguage` → final. Checked before the first call too (`supports`, with the transcript's
   `language`, else `NLLanguageRecognizer` on a sample). No English summary of a Polish meeting.

Outcomes: failed chunks under half of the spoken time → the file is written **partial**, with the banner and
each time range, and "Summary incomplete". Half or more → no file, `failed`. Reduce failed → the cited sections
are written, the Summary section is the gists in order, no title, banner "The overview could not be written."
Cancelled → no file, no notice, as today. The existing capture banner stays first on this route too.

Healing across runs (PR 4, both routes): `pending-summaries.json` in the app data folder holds the transcript
path, the route, a hash of the endpoint (never the URL), the failure kind, attempts and dates. Only transient
failures are stored. Retried at launch, on wake or mount, and after any summary succeeds: in order, one at a
time, never while transcribing. Skipped when `-summary.md` exists; dropped when the configured route differs;
given up after 5 attempts or 7 days, with one notice; one notice on a late success. Paths follow a rename.

### 4.7 Record and scheduling

- `SummaryDisclosure.onDevice(generated:)`: `summary_endpoint: "on-device (Apple Intelligence)"`,
  `transcript_transmitted: false`, no host; stamped before the first call and on success through
  `stampDisclosure`, which never un-says an earlier transmission.
- `metadata.summary`, in the same write as the success stamp: `route`, `generated_at`, `os_version`,
  `context_tokens`, `chunks_total`, `chunks_failed`, `partial`, `uncited_items`, `suggested_title`,
  `title_applied`. The notes themselves live only in the Markdown. Log privacy as `docs/pipeline.md` sets it.
- The summary starts where it does today (after the rename dialog, `.utility`), and `prewarm()` is called
  then, not at Stop. One job at a time; none starts while the app is `.transcribing` or processing a chunk. A
  job may run during a recording (back-to-back meetings); PR 2's device test confirms or reverses that.
  Nothing here touches an audio callback, the capture queue or the helper.

## 5. Tests (Swift Testing, red-first)

All logic runs through the seams with scripted fakes. No test behind `#if compiler`; "N tests not run" stays 0.
CI's VM has no Apple Intelligence, so the real model is never asserted on there.

- `SummaryRouteTests` — each key value; absent keeps today's behaviour; unknown reads off; an old config
  decodes unchanged; choosing Apple Intelligence disables the endpoint block. Golden config updated.
- `TranscriptChunkerTests` — turns kept whole; oversized turn and line; gap-free numbering; 4096 against
  8192; nil counter; trim stops at 3 rounds; empty transcript.
- `MapReduceSummarizerTests` — happy path; bad citations dropped and counted; foreign owner Unassigned;
  duplicates merged; overflow split; guardrail falls back and parses; a refusal sentence fails the chunk;
  partial ranges; half or more throws; rate limits are transient; reduce failure; never two calls at once;
  cancellation writes nothing. `OnDeviceModelFailureTests` — every case name of both error families.
- `MeetingNotesRendererTests` — order; empty sections omitted; lines to times; corrupt time; banner copy; a
  `#` line cannot forge a heading. `SuggestedTitlePolicyTests` — empty and "<App> call" eligible; typed,
  calendar and dialog names kept; setting off; ungrounded, generic, over-long, multi-line titles.
- `MeetingSummarizerTests`, `SummaryDisclosureTests` (added) — on-device stamps; a transcript once sent to a
  remote host still says so; `metadata.summary`; capture banner first; partial and unavailable outcomes.
- `ModelFitTests` — exactly one Recommended per class at 8, 16 and 32 GB; disk for a first download and a
  re-download; each cannot-run reason; nothing hidden. `ModelCatalogTests` — order, five traits, revision.
- `ModelInstallStateTests` — every transition; failure then Retry; two rows independent. Installer with
  fakes: a failed download leaves the working model; deleting the model in use picks the fallback or none.
  `ModelsPromptTests` — once per revision. Engine pin — a Save mid-recording does not reach its later chunks.
- `PendingSummariesTests` (PR 4) — transient only; idempotent; route change drops; bounds; order; rename.
  `AirgapSourceTests` — `PrivateCloudComputeLanguageModel` and `LanguageModelFeedback` appear nowhere in the
  sources; `import FoundationModels` in exactly one file.

## 6. Docs to update

`CLAUDE.md` file map; `AGENTS.md` (the download rule, if question 3 is a yes); `docs/pipeline.md` Stage 10
and Setup; `docs/parameters.md` (three keys; the constants of §4); `docs/gotchas.md` (context 4096 / 8192;
permissive guardrails are String-only; error types differ between 26 and 27; `GenerationOptions` labels;
background rate limit; one session per call); `ARCHITECTURE.md`; README (features, test count);
`.github/claude-review-prompt.md` (no off-device model class); `scripts/test-checklist.md`: AI models step
(download, close the window mid-download, fail and Retry, low disk, Preparing), on-device summary short and 60
minutes, Apple Intelligence off, unsupported language, not-captured side, naming, an updated install with an
endpoint untouched and prompted once, delete the model in use. `docs/app-store-blockers.md`: no entry, public
API only. Version: MINOR.

## 7. Quality evaluation

Never a real recording in the repo or CI. The owner's local corpus may be run locally; nothing from it is kept.

- **Corpus S (synthetic, `say`)**: eight scripted meetings with a truth file each: planted decisions, action
  items with owner and deadline, open questions, and distractors (a rejected proposal, an intention nobody
  agrees to, small talk, a repeated phrase). 5, 30 and 75 minutes; two to five voices; English, German,
  French; one with the remote side not captured; one with HR and medical vocabulary to probe guardrails.
  Rendered with `say` and run through `Parley transcribe`, so recognition and diarization errors are real.
- **Corpus A (public)**: AMI meetings with manual transcripts and reference abstractive summaries (abstract,
  decisions, actions), fetched by script to a cache outside the repo and converted to Parley's JSON.
- **Harness** `tools/summary-eval/`: runs a route over a corpus through `Parley summarize`, scores against
  the truth (an item matches a planted fact at 0.6 word overlap), writes a dated report to `docs/benchmarks/`.

| Metric on Corpus S | Gate (the first run calibrates) |
|---|---|
| Action items: recall / precision / owner correct among matched | ≥ 0.80 / ≥ 0.85 / ≥ 0.90 |
| Decisions: recall / precision / distractors listed as decisions | ≥ 0.75 / ≥ 0.85 / ≤ 1 per meeting |
| Citation within 2 lines of the planted line | ≥ 0.95 |
| Decisions or actions matching nothing in the transcript | 0 across the corpus |
| Titles grounded (read by hand) | 8 of 8 |

Run at both window sizes (a debug override forces 4096 on macOS 27), with time per 10 minutes of meeting and
memory pressure, on the M1 Air 16 GB before the default goes on. The endpoint prompt on the same corpus is the
reference bar, run when the shared LM Studio is free (`~/.lmstudio/SHARED-USE.md`). Corpus A: recall reported,
not gated; five summaries read for invented content. Recorded replies become fixtures for the fake, and the
catalog's Accuracy and Speed lines for Apple Intelligence are written from this report.

Apple Intelligence is Recommended, and on in Setup, only when the gates pass at 4096. If they pass only at
8192, it is Recommended on macOS 27 and listed without the badge on macOS 26.

## 8. PR slicing

This week is the push: PRs 1, M1, 2 and M2. E is tooling only and can run beside them. Every PR: code council,
`just ci`, `/ci-review` rounds, draft first; the reviewer is a different model from the builder.

| PR | Goal | Main files | Size (code + tests) | Builder | Reviewer | Order |
|---|---|---|---|---|---|---|
| **1 Summary core** | Route, config keys, seam, chunker, map-reduce, renderer, title policy, `onDevice` disclosure. No model, nothing visible. | §4.1's pure summary files, `Config.swift`, `SummaryDisclosure.swift`, `SummaryProvider.swift` | ~1,100 + ~1,000 | Opus, high: several new files, one design | Fable, high | Day 1 |
| **M1 Model core** | Catalog, fit, install state, installer seam with the FluidAudio installer, engine pin. Nothing visible. | §4.2's Core files, `TranscriptionRunner.swift`, `EngineID.swift` | ~600 + ~600 | Opus, medium: clear spec, pure logic, one delicate pin | Fable, high | Day 1, parallel with 1 |
| **E Eval** | Corpus S, AMI fetch, scorer, baseline on the endpoint route. | `tools/summary-eval/` | ~600, no app code | Sonnet, high: self-contained | Opus, medium | Parallel, any time |
| **2 Provider** | Apple adapter, `OnDeviceSummaryProvider`, summarizer routing and outcomes, `SummaryRunner`, CLI, `metadata.summary`. Reachable by config key only. Device test and eval report in the PR. | Adapter, provider, `MeetingSummarizer.swift`, `MenuView.swift`, CLI files | ~600 + ~500 | Opus, high: new framework, two error families | Fable, high | After 1 |
| **M2 Models UX** | AI models step, chooser, Manage Models, `ModelDownloadCenter`, Summary rows and tab, "Open Summary", the prompt, docs, `AGENTS.md` wording. | `SetupView`, `SettingsView`, `MenuView`, the two new views, the center | ~900 + ~200 | Opus, high: Setup gate, Save semantics and download lifetime in one change | Fable, high | After M1 and 1; live status needs 2 |
| **3 Naming** | Apply the title through `SessionRenamer`. | `SummaryRunner`, `RenameWindowController` | ~250 + ~250 | Opus, high: rename ordering | Fable, high | Next week |
| **4 Heal** | `PendingSummaries`, both routes (#178). | store, `SummaryRunner`, `SystemEventObserver` | ~400 + ~400 | Opus, high | Fable, high | After 3 |
| Later | Map-reduce and citations for endpoints (#36, #157); templates (#38); endpoint pre-warm; B. | — | — | — | — | Unscheduled |

Apple Intelligence becomes the Setup default in M2 and only once §7's gates pass; until then M2 ships the row
without the badge and off.

## 9. Risks

- **Rate limiting of a menu-bar app.** If macOS counts Parley as a background app, long meetings may hit
  `rateLimited`. Measured first in PR 2 from the packaged app, not a CLI. If severe, the job runs while the
  rename dialog is frontmost, or heals in PR 4.
- **A small model's quality.** Citations checked in code, cited items never rewritten, §7's gates.
- **Guardrails on ordinary work talk** (HR, health, legal). Guided generation cannot use the permissive mode;
  the plain fallback can. The rate is unknown until the probe meeting runs.
- **Time on the M1 Air at 4096**: about 7 map calls per hour of meeting, unmeasured. Target: 5 minutes.
- **Apple changes the model**: the record keeps `os_version`, the eval re-runs per macOS minor release. **Two
  SDKs**: CI builds with 26, releases with 27. **Mixed-language meetings** go by the dominant language.
- **One real choice per class today.** The chooser and Manage Models are built ahead of B and of a second
  transcription model. What pays off now is Preparing, per-row Retry, the disk check and downloads that outlive
  the window. If the week is tight, M2 ships those and the Summary row first, the chooser last.

## 10. Open questions for the owner

1. **Should the suggested title rename an unnamed recording by itself, or only be shown?**
   Recommended: rename, only for an empty name or "<App> call", announced, with the Settings toggle.
2. **Build the bundled summary model (B) for macOS 15 and Macs without Apple Intelligence?**
   Recommended: not now. Ship A, run §7, revisit B if the gates fail at 4096 or such users ask. Until then
   their Summary row reads "Not available on this Mac" with "your own model" as the way in.
3. **May Manage Models download at the click, not only on Settings Save?**
   Recommended: yes. It is as explicit as Setup's Download button, and a Download that waits for a Save in
   another window is what non-experts would miss. `AGENTS.md`'s rule is reworded in M2.
