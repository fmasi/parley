# parley: instructions for coding agents

Every coding agent reads this file: Claude Code (through `@AGENTS.md` in CLAUDE.md), Codex, Copilot,
Cursor and others. The owner doesn't read code. The checks below and the one Claude review on
GitHub are the safety net, so follow them exactly.

Parley is a macOS menu-bar meeting recorder (Swift: SwiftUI app, XPC audio-capture service,
`TranscriberCore` library). It records the mic and the system audio as separate streams and
transcribes and diarizes them on the Mac. It protects a courtroom-grade record of a meeting that
never leaves the Mac. The worst failure is a silent wrong answer, such as a recording that looks
healthy but lost one side of the call (#220). Architecture, capture internals and debugging are in
`CLAUDE.md` and `docs/`.

## How work lands here

The full process, and why each step exists: [docs/development-process.md](docs/development-process.md).

1. Branch from `main`. Never commit on `main`. Group related bugs and features into one PR; file a
   second, unrelated defect found mid-branch instead of bundling it.
2. Commit in small steps. The pre-commit hook (lefthook) runs gitleaks, shellcheck and actionlint,
   and refuses a staged file that contains a real recording's name (#275). Once per clone:
   `lefthook install`.
3. `just ci` must pass before every push. The pre-push hook runs it (~10 minutes: the serial suite).
4. Push the branch and open a draft PR: `gh pr create --draft --fill`. CI does nothing on drafts.
5. Review locally before asking for the GitHub review: a code council over the full diff
   (development-process §2), then `/ci-review` in Claude Code. Fix what they find. A change to
   capture, audio or the pipeline is device-tested on a real Mac, with the measurement in the PR
   description or commit message.
6. Push, WAIT until the push has landed, then run `gh pr ready`. That runs CI once and the one
   Claude review. Marking ready in the same second as a push can review the previous commit.
7. The merge needs `test`, `red-first` and `review / review-gate` green. The gate is green while
   the PR has the label `claude-reviewed` and not `claude-blocked`. Only the review workflow (or
   the owner) sets those labels.
8. `claude-blocked` means the review found a Critical issue. Fix it, push, then ask for a re-review
   by removing and re-adding `ready-for-review`:
   `gh pr edit <N> --remove-label ready-for-review && gh pr edit <N> --add-label ready-for-review`.
   An `@claude review` comment gets an answer, not a verdict: it doesn't move the gate.
9. Release: decide PATCH vs MINOR deliberately (development-process §5), then follow
   `docs/release-checklist.md`.
10. The rules bind everyone, the owner included. Nobody bypasses them.

## Commands

`just --list` shows every recipe. The ones that matter:

- `just ci`: exactly what CI runs (workflow lint, the toolchain report, the serial Swift suite, the
  release-tooling tests, the red-first gate), then the app-bundle build, which CI doesn't do.
- `just workflows`: actionlint + zizmor on `.github/workflows`, as the `test` job runs them.
- `just toolchain`: this Mac's Swift and macOS, and "N tests not run on this toolchain" (the tests
  an older Swift doesn't compile or an older macOS skips). CI prints the same in each job summary.
- `just test`: fetch the AMI fixture, then the whole suite serially with the ground-truth guard armed,
  in a throwaway home and under a canary over the real recordings, Parley's app data and its
  LaunchAgent (#313). Run a single suite with `bash scripts/swift-test.sh <Suite>`, which creates
  and checks the throwaway home and passes the standard flags. Never set `CFFIXED_USER_HOME` inline
  (`CFFIXED_USER_HOME="$(…)" swift test`): when the command fails, the value is empty, which means
  the real home. The test bundle refuses to start in the real home (`SwiftTests/TestHomeGuard`).
- `just release-tools`: the stdlib tests of the release scripts (appcast, publish, feed verifier),
  of the red-first gate's own classifier, and of the test home's cleanup (#355).
- `just red-first [base]`: the PR's changed tests must be RED at the merge base and GREEN at HEAD.
  It runs under the same canary, since it runs the merge base's old tests too.
- `just build`: build the app bundle (app + XPC service) without installing it. A debug build: it
  reuses what the test step compiled.
- `just secrets`: gitleaks on the staged changes (the pre-commit hook runs it).
- `just lint`: shellcheck the scripts (not part of CI).

Not recipes: `python3 scripts/dev.py` builds a release build, installs it to /Applications and
relaunches the app (`--debug` also tails the log; `--debug-build` builds unoptimised, for the inner
loop only, never for a real meeting or a timing); `scripts/release.sh` and `scripts/publish.sh` build, sign and publish
a release (see `docs/release-checklist.md`).

## Repo rules

- **Tests.** New or changed behaviour comes with Swift Testing tests in `SwiftTests/TranscriberTests/`
  (happy path, edge cases, invalid input). A bug fix comes with a test that fails without it: the
  `red-first` check runs the changed tests at the merge base and requires them RED there.
  `RED-FIRST-EXEMPT: <reason>` in a test file is only for characterization tests of existing
  behaviour and for the documented diarization-fixture gap. The marker exempts the whole file for
  as long as it stays in it, in every later PR too: remove it when its reason expires. A test file
  renamed and changed in the PR is gated under its new name. RED means the tests ran and failed, or
  a gated (not exempt) changed test file did not compile. A merge base that cannot be
  resolved, built or run fails the check as "could not build the parent — not RED"; when SwiftPM
  cannot check out a dependency locally, `swift package purge-cache` rebuilds its cache.
- **Testable seams.** The test target links only `TranscriberCore` and `VerifyEdSignatureCore`, plus
  the test-only `TestHomeGuard` (a C constructor that stops the test process in the real home).
  Decision logic (capture health, permission state, recording lifecycle) goes in `TranscriberCore`
  behind a protocol seam and is tested there with fakes; `AudioCaptureHelper/` and `TranscriberApp/`
  stay thin.
- **The test suite runs serially.** `--no-parallel`, the timeouts, the caches, the conditional
  cancel and the `red-first` job in `test.yml` are load-bearing (their comments say why). Don't
  loosen them. `PARLEY_REQUIRE_AMI_FIXTURE=1` makes a missing fixture a failure, never a skip.
- **CI toolchain.** `test` and `red-first` run on GitHub's `macos-26` image (arm64) with its
  default Xcode: Xcode 26.6, Swift 6.3 and macOS 26 when this was written. `runs-on` in `test.yml`
  is the source of truth, and each job's summary prints the exact versions. Development uses
  Xcode 27 (Swift 6.4), which GitHub offers only as a preview image, so CI's Swift is one minor
  version behind: a Swift 6.4-only language feature or an unguarded macOS 27 API fails the CI
  build. The same summary prints "N tests not run on this toolchain" (`just toolchain` locally).
  N is 0 today and must stay 0: don't put a test behind `#if compiler(...)`, and say so in the PR
  if a change makes N anything else.
- **No silent audio loss.** Every way capture can stop, turn to zeros or be padded over must
  surface as an anomaly the user sees, for as long as it lasts. A denied or revoked permission
  never produces a normal-looking recording.
- **Real-time audio.** Nothing on an audio callback or capture queue blocks, takes a contended
  lock, awaits, allocates or logs per buffer, or hops to the main actor. The main thread never
  waits on a device, the HAL or XPC.
- **Airgap.** Meeting audio and transcripts leave the Mac by two paths only, both off by default and
  both stamped in the transcript. (1) The user's configured summary endpoint, stamped by
  `SummaryDisclosure`. (2) A local MCP client the user enables in Settings (`agent_access`), over
  stdio only (`Parley mcp`), read-only: no network listener, no write tools, and no audio. Every
  read is logged before anything is returned (if the log line cannot be written, nothing is
  returned) and the app stamps it into the transcript's `metadata.disclosure`. Parley cannot see
  where the client sends what it reads, so a content read counts as transmitted. Screenshots leave
  only through that logged read (`get_screenshots`), re-encoded as JPEG, never with a window title,
  a file path or image metadata. Parley's Apple Events (scripting) carry commands and their status
  only, never meeting content. Not a third path:
  the user moving their own meeting to another app on this Mac by an explicit click (Copy, Send to
  Notes/Obsidian/Bear, Reveal in Finder), never automatic and never in the background; the UI says
  that app may sync it. Nothing else may carry meeting content out. No telemetry, analytics or crash reporting.
  Models download only during Setup or on Settings Save, never at recording or transcription time.
- **Privacy and secrets.** Log privacy per docs/pipeline.md: names and transcript text `.private`,
  paths `.sensitive`, only counts and status `.public`. The summary API key lives in the Keychain
  only. Tests and fixtures use synthetic audio (`say`) or the public AMI corpus, never a real
  recording.
- **Voice prints (#68).** A voice print is biometric data. It exists only in the encrypted store
  (`VoiceprintStore`) and in process memory: never in a transcript, a `.diag` file, a log line, a
  notification, a fixture or a test snapshot. One exception: while a recording is processed,
  `session.json` holds per-chunk speaker vectors for matching voices across chunks. They are keyed
  by chunk-local labels only, never a name or person id, nothing builds or matches a print from
  them, and they are deleted when the session finalizes (a session that never finalizes keeps them
  until recovery finishes it). Unnamed prints expire after `speaker_memory_pending_days` (30 by
  default). The speaker-memory files are
  `SpeakerMemoryTypes.swift`, `SpeakerMemoryPolicy.swift`, `SpeakerMatcher.swift`,
  `VoiceprintStore.swift`, `SpeakerPrintExtractor.swift`, `SpeakerChunkPrints.swift`,
  `SpeakerMemoryBackfill.swift`, `SpeakerRecognizer.swift`, `SpeakerEnrolment.swift`,
  `SpeakerMemoryNotice.swift` and `VoicesSettings.swift`; none of them has network code. Their logs follow the rule above: names `.private`, only counts and status
  (a tier is a status) `.public`, with one addition: a score may be `.public` only with no name and
  no person id beside it. With `speaker_memory` off nothing is recognised or learned; the store is
  opened only by Settings → Voices and by the launch sweep that deletes unnamed prints past their
  `speaker_memory_pending_days` (it only deletes: it never reads a print to match or learn).
- **Data.** Transcripts are never deleted. `StorageManager` deletes only the oldest `.m4a`
  archives, within the configured quota, and never an archive of a session that still has a
  session file in its folder (`session.json`, `session-*.json`): for its chunks that is the only copy.
- **Updater.** Never weaken Sparkle's EdDSA verification, `SUPublicEDKey` or the feed URL.
- **Docs move with the code.** Update `CLAUDE.md`'s file map, `docs/parameters.md` (config keys,
  defaults), `docs/gotchas.md` (append new items), `scripts/test-checklist.md` and the README test
  count when they change.
- Follow the conventions in the existing code and in `.github/claude-review-prompt.md`, the rubric
  the Claude review applies.

## Never

- Never merge with `gh pr merge --admin`, and never try any other way around the ruleset.
- Never use `--no-verify` (on `git commit` or `git push`) to skip the hooks or `just ci`.
- Never add the `claude-reviewed` label yourself, and never remove `claude-blocked`. Only the review
  workflow and the owner do that.
- Never push to `main`. Every change goes through a PR.
- Never commit secrets, tokens, `.env` files, personal data, real recordings or transcripts.
