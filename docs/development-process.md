# Development process

How work gets from an idea to a release. This exists because the alternative — fixing bugs one at a
time, straight to CI, and versioning by feel — let a diarization bug that merged **every speaker into
one** ship for months, invisible to the entire test suite.

## 1. Group related work into one PR

Fix related bugs and features **together**, in a single branch. A PR should be one coherent story a
reviewer can hold in their head.

- **Group:** bugs in the same subsystem, a fix and the test that proves it, a fix and the docs it
  invalidates.
- **Don't group:** unrelated subsystems. If a second, larger defect surfaces mid-branch, **file it and
  leave it** — bundling it makes the branch unreviewable. (Example: the crash-recovery cluster #135 was
  found during #136 and deliberately left out.)

Grouping matters because bugs in one subsystem are usually *entangled*. Fixing them one at a time
means each fix is reviewed without the context of the others — which is how a fix for one bug ends up
reintroducing another.

## 2. Code-council the PR BEFORE it goes to CI

Run a multi-agent adversarial review over the **complete diff** before pushing for CI.

A council is: several reviewers, each with a distinct lens (correctness, boundaries, silent failure,
robustness/tests), whose findings are then attacked by independent skeptics tasked with *refuting*
them. Only findings that survive get reported.

**Why before CI, not after:** CI proves the code compiles and the tests you thought to write pass. It
cannot tell you the tests are asserting nothing, that a merge function ships no bytes, or that the
alarm you just added will cry wolf on every meeting. Those all happened, and a council found all
three.

**Take the council's findings on your own new code seriously.** Both councils run so far found real
bugs *inside the code written to fix the previous bug*:

- A locator that silently shifted the timeline past a missing chunk — and a test that asserted the
  broken behaviour as correct.
- A rate-drift watchdog that false-fired on a healthy recording and then **disarmed itself for the
  rest of the session**.
- A classifier that still routed one input shape to the wrong file — the exact bug it was written to
  fix.

Fix the must-list, then push.

## 3. Then CI, and monitor it — but bound the review loop

Run `just ci` (the exact CI checks, locally), push, open the PR as a **draft** (CI skips drafts),
then `gh pr ready`: that runs CI and the Claude review once. Watch the checks. Later pushes re-run
the tests only; to ask for another review round, remove and re-add the `ready-for-review` label.
The review ends with a verdict: a **Critical** finding labels the PR `claude-blocked`, and the
required `review / review-gate` check blocks the merge until a re-review passes (or the owner
overrides). An `@claude review` comment gets an answer, not a verdict, so it doesn't move the gate.
Below Critical, resolve what's *pertinent*. The load-bearing word is pertinent, because an
automated reviewer has a structural bias you must counter:

**The review bot only ever adds code.** Its incentive is to find something to say, and "find
something" almost always resolves to "add a guard / handle this edge / distinguish that case."
It will never tell you to delete a line or that the change is simpler than you made it. Comply
uncritically and a bug fix grows into defensive sprawl across many rounds — and more lines is
more surface for the *next* bug, which is the disease, not the cure. With an AI author this is
acute: the agent will cheerfully generate code for every suggestion.

So apply a filter, the same one you'd apply to your own code:

- **A finding is fixed only if it reduces expected harm more than the code it adds.** "Cheap to
  fix" is not the bar. Net-negative lines, or a real bug, is the bar.
- **If a finding cannot be reduced to a test that goes RED without the fix, it is an opinion, not
  a defect** — and opinions must not cost lines. Reply, don't patch.
- **The severity should be falling each round.** If round N is finding smaller things than round
  N-1, the bot is converging — stop when it reaches nitpicks, don't chase it to zero. Endlessly
  satisfying a reviewer that cannot say "enough" is how a PR never merges.

CI itself must be able to catch the class of bug you just fixed. If it can't, **that is part of
the fix** — the AMI ground-truth guard is run with `PARLEY_REQUIRE_AMI_FIXTURE=1` because those
regression tests once skipped silently in CI, so the suite reported green while asserting nothing.
(It had its own `diarization-guard` job until 2026-09-04; the tests live in the `TranscriberTests`
target, so that job was rebuilding the whole package to run something the `test` job had already
compiled. Merging them changed no coverage — the env var, not the job, is what makes the guard
unskippable.)

**Known CI gap — the red-first gate cannot judge diarization tests.** The `red-first` job does not
fetch the AMI fixture or set `PARLEY_REQUIRE_AMI_FIXTURE`, so anything you add or change in
`DiarizationRegressionTests` SKIPS there. The gate counts a skip as passed, so it concludes your new
test "passes at the parent commit" and **fails the PR** — a false failure on exactly the
fix-plus-regression-test PR the gate exists to reward. Mark such a test
`RED-FIRST-EXEMPT: <reason>`, verify it locally with the fixture present
(`bash scripts/fetch-diarization-fixtures.sh`), and rely on the `test` job — which does run it — for
the real signal.

**A `RED-FIRST-EXEMPT:` marker lasts as long as it is in the file.** It exempts the whole file from
the gate in every later PR, not only the one that added it. A reason such as "this file's only
change in this PR is…" is false from the moment that PR merges, and six files carried such markers
until they were removed (#260). Remove a marker when its reason expires; a later PR that adds a
characterization test next to a production change adds a fresh one with its own reason.

**RED is a verdict on the tests, not any non-zero exit.** The gate resolves the packages, builds the
production targets, builds the tests, then runs them, at the merge base and again at HEAD. It is RED
only when the tests ran and failed, or when a gated changed test file did not compile against the
merge base. A compile error only in a `RED-FIRST-EXEMPT` file is not RED (#297): the gated suites
never ran, so nothing shows they fail without the fix, and an exempt file that cannot compile at the
merge base is not the characterization its marker claims. A test file renamed and changed in the PR
is gated under its new name; one renamed without a change is not. If the merge base cannot be resolved, built, linked or run, the gate fails with "could not
build the parent — not RED" and names the step. It used to pass: on one Mac SwiftPM could not check
a dependency out of its local cache, nothing compiled, and six pushes went through as "RED at
parent". When that message appears locally with "Couldn't check out revision" or "unable to read
tree" above it, run `swift package purge-cache` and push again. A test that crashes the test process
at the merge base also lands here (no summary is printed): make it fail with an assertion instead.

**What CI cannot cover:** anything needing real audio hardware — the capture path, Bluetooth/HFP
behaviour, ScreenCaptureKit, the Core Audio tap. These require device validation on a real Mac,
and the measurements belong in the commit message.

### Merge blockers that are not test failures

Each of these held up a merge while every test was green. All four were met while landing a stack
of PRs (#266) and its follow-ups.

**A retargeted PR has no code-scanning result.** Code scanning here is GitHub's default CodeQL
setup (a repository setting; there is no workflow file for it). A PR opened against a branch other
than `main` and later retargeted to `main` has no code-scanning run for its head commit, and the
merge stays blocked until one exists. A push to the PR triggers the run. Closing and reopening the
PR does not.

**A cancelled required check blocks the merge even when its twin passed.** Pushing to a PR and
changing its base at the same moment starts two `Tests` runs. They share a concurrency group
(`test.yml`: the workflow plus the ref, with `cancel-in-progress` for PR events), so one of them is
cancelled. The cancelled run's `test` counts as a required check that did not pass, although the
other run went green. Re-running the cancelled run clears it.

**A stacked branch cannot merge its parent's squash commit.** The repo squash-merges, so once the
parent PR is merged, `main` holds one new commit whose content the stacked branch already has as
many commits. Merging `main` into the stacked branch then conflicts everywhere. Instead, merge the
parent branch's real history into the stacked branch (`git merge <parent-branch>`); when the
stacked branch's tree matches what `main` plus its own work should be, record `main` as merged
without taking anything from it: `git merge -s ours origin/main`. Check the trees first
(`git diff <parent-branch> origin/main` must print nothing), because `-s ours` discards whatever
`main` has that the branch does not. Simpler still is not to stack: branch from `main`, one PR per
piece of work.

**A build started from a git hook fails to resolve its packages unless git's environment is
dropped.** Git exports `GIT_DIR` and its sibling variables to every hook. SwiftPM checks its
dependencies out with `git`, and with those variables set its `git` acts on this repository
instead of the dependency's checkout. In a tree that already has a build directory nothing is
checked out, so nothing shows. In a tree that has never been built the checkout fails ("unable to
read tree", "Couldn't check out revision"), and the red-first gate always builds such a tree: the
throwaway worktree of the merge base. Three places drop the variables, each with
`unset $(git rev-parse --local-env-vars)`: the `pre-push` hook in `lefthook.yml`, before it runs
`just ci`; `scripts/verify-regression-tests.sh`, at its top, so the gate is safe whoever calls it;
and `scripts/test-verify-regression-tests.sh`, whose throwaway repository's `git init` and commits
would otherwise act on the real repository. Git then finds the repository from the working
directory. A new script that runs `swift` or `git` and can be reached from a hook needs the same
line (#260).

## 3a. Then a simplification pass — the only step that removes

Nothing above removes code. The council adds findings, the bot adds guards, the author adds
features. Before merge, run one pass whose *only* permitted output is deletion or consolidation:
duplicated logic collapsed, dead branches removed, a guard that a type could enforce instead,
three checks that were really one. If it can't be made smaller, that's a fine answer — but the
question has to be asked by someone, because no other step in the loop asks it.

Less code is the goal, not a side effect. Every line is a liability the product carries forever.

## 4. Device-test before merge

Anything touching capture, audio, or the pipeline gets tested on real hardware with a real recording
before merge. State the measurement, not the impression: *"56.7% zero-padding → 5.8%"*, not *"sounds
better"*.

A change that moves memory (a model, a decode, a buffer the size of a recording) also gets a run of
the manual **Memory fit** workflow (`gh workflow run memory-fit.yml --ref <branch>`): the whole
pipeline on the AMI fixture on an M1 runner with 7 GB, at both `diarization_compute_units` values,
with the peak footprint per stage in the job summary. Paste the table into the PR. It never runs by
itself, and it is not a required check ([benchmarks/memory-fit.md](benchmarks/memory-fit.md)).

## 5. Decide the version deliberately

Pre-1.0, we use `0.MINOR.PATCH`, and the numbers are **cheap signals, not a spec**. The codebase is
young and moves fast; a rule that bumps MINOR on every behaviour change inflates it until it means
nothing — and a version number that goes up on everything communicates nothing.

| bump | when |
|---|---|
| **PATCH** (`0.8.1` → `0.8.2`) | Fixes. **Including fixes that change output** — restoring behaviour to what it should always have been is a fix, not a feature. Also: internal tooling, diagnostic config knobs, tests, docs. |
| **MINOR** (`0.8.x` → `0.9.0`) | Something **meaningful** shipped: a real capability, a milestone, a change of direction. The kind of thing you'd put in a changelog headline for its own sake. |

**The version number is a weak channel; don't overload it.** When a *fix* materially changes what
users' transcripts say, the right response is not to spend a minor version on it — it is to say so
loudly where they will actually see it:

- Lead the release notes with the user-visible consequence, in plain words, including what they
  should do about it ("re-run affected recordings").
- For a fix that changes the recording pipeline itself, consider Sparkle's
  `minimumAutoupdateVersion` so the update prompts an explicit **Install** rather than silently
  swapping the pipeline under someone mid-meeting.

Ask explicitly, per release: *is this meaningful, or is it a fix?* Write the answer down. Don't default.

## 6. Release

Follow [release-checklist.md](release-checklist.md). Then:

- Advance the line's release branch (`release/v0.8.x`) to the new tag.
- Keep one release branch **per minor line** (`release/v0.6.x`, `release/v0.7.x`, …) so any released
  line can be returned to without archaeology. Tags pin the point; the branch is where you'd actually
  work.

---

## The principle underneath all of this

The product's value is a **courtroom-grade record of a meeting**. That makes a *silent wrong answer*
the worst possible failure — worse than a crash, worse than a lost recording, because the user cannot
know to distrust it.

Every rule above is downstream of that:

- Group related work, because entangled bugs hide in the gaps between fixes.
- Council before CI, because the tests you wrote cannot find the bug you didn't imagine.
- Measure on device, because "sounds fine" is how 54% silence padding passed for correct audio.
- Version honestly, because a user whose speaker labels just changed deserves to know.
