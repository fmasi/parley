# Release checklist (Sparkle auto-update)

Publishing a Parley update. The build/sign step is device-local (the EdDSA private key lives only
in the maintainer's login Keychain); everything else is guarded by scripts and CI.

## Branch model (important)

- **`main` = the live 0.9.x development / Sparkle line.** Releases cut from here are published on the
  **current** line and take GitHub's "latest" — that's what `SUFeedURL`
  (`releases/latest/download/appcast.xml`) resolves to.
- **`release/v0.8.x` = the frozen stable line.** Critical backports only; big refactors never land
  here. A 0.8.x maintenance release is published on the **stable** line (`--line stable` →
  `--latest=false`) so it cannot hijack "latest" from the 0.9.x feed and silently 404 it for every
  installed client (#110).

## Prerequisites (one-time)
- EdDSA signing key pair generated (`generate_keys`), private key in the login Keychain,
  `SUPublicEDKey` in `packaging/Info.plist`. Back up an exported copy (`generate_keys -x`) outside
  the repo; never commit it (`.gitignore` blocks `*.pem` / `sparkle_private_key*`).
- `SUFeedURL` → `https://github.com/fmasi/parley/releases/latest/download/appcast.xml`.
- Python 3 and `swift build` have been run once (Sparkle SPM tools resolved under `.build/`).

## Per-release steps

1. **Merge everything for this release to `main`** and confirm it's green: the required checks
   (`test`, `red-first`, `review / review-gate`) and code scanning (AGENTS.md, "How work lands here").

2. **Write the release notes — one file, the single source of truth:**
   ```bash
   $EDITOR release/release-notes/<version>.md    # e.g. release/release-notes/0.9.0.md
   ```
   This becomes both the GitHub release body **and** (rendered to HTML by `release.sh`) the Sparkle
   in-app notes pane — they can no longer drift or ship blank.

3. **Tag on `main`, after the squash merge:**
   ```bash
   git checkout main && git pull
   git tag v<version> && git push origin v<version>
   ```
   Never tag a branch that will be squash-merged, a pre-release tag (`-beta.N`) included. The repo
   squash-merges, so the branch's commits never become ancestors of `main`: the tag stays on the
   branch, and every build from `main` goes on reporting the previous version, because
   `package_app.sh` takes the version from `git describe --tags`. This happened with
   `v0.9.0-beta.2`: it was put on the capture-reliability branch before the merge, and `main`
   described itself as `v0.9.0-beta.1-<n>-g<sha>` afterwards. Check with
   `git describe --tags` on `main` before building: it must print the tag you just made.

4. **Build, sign, generate the appcast:**
   ```bash
   bash scripts/release.sh <version>
   ```
   Builds `--release`, archives to `release/Parley-<version>.zip` (symlinks preserved), **renders
   `release/updates/Parley-<version>.html` from step 2's markdown**, and runs `generate_appcast`
   (signing every archive in `release/updates/` with the Keychain key and regenerating
   `appcast.xml` + `*.delta`). Its existing guards abort on a dirty tree, a tag mismatch, an
   ad-hoc-signed build, or a Keychain-key/`SUPublicEDKey` mismatch.

5. **Publish (guarded):**
   ```bash
   bash scripts/publish.sh <version> --line current  # the live 0.9.x line — takes latest
   bash scripts/publish.sh <version> --line stable    # a 0.8.x maintenance patch — NOT latest
   ```
   `--line` is **required** (no default): forgetting it on a 0.8.x patch would silently take
   "latest" and 404 the 0.9.x feed (#110). `publish.sh` checks the required artifacts exist, globs
   any deltas safely, passes an **explicit** `--latest`, and on success runs
   `scripts/verify-release-feed.sh` immediately to confirm the published feed is intact.

6. **The feed is watched automatically.** `.github/workflows/release-feed.yml` re-verifies the
   published feed on every release event **and daily** (the cron catches a release later converted
   to draft/deleted silently reverting "latest"), opening an issue if it ever breaks. To check by
   hand any time:
   ```bash
   bash scripts/verify-release-feed.sh [<version>]
   ```

## Offline pre-flight (optional but recommended)

`bash scripts/sparkle-dryrun.sh` stages this build as an older+newer pair, serves a signed appcast
over localhost, and walks Check-for-Updates → download → EdDSA-verify → install → relaunch,
confirming TCC permissions (Microphone, Screen Recording) survive the update (#114.3). Fully offline;
no throwaway GitHub release needed.

## Notes
- Never silent-install: the app does not set `SUAutomaticallyUpdate`; every update prompts —
  intentional for a recording app (never interrupt an active recording).
- `release/updates/` is a **persistent accumulation folder across releases** (git-ignored), so
  `generate_appcast` can keep producing delta patches. If it's empty on a fresh machine, releases
  still work (Sparkle serves the full zip); repopulate it by re-downloading prior releases' zips
  from their GitHub release pages to resume deltas.
- The feed is **not signed** (no `SURequireSignedFeed`), and `release.sh` relies on that:
  `fix_appcast_urls.py` rewrites `appcast.xml` after `generate_appcast` wrote it. The archives are
  EdDSA-signed either way (`SUPublicEDKey`). Sparkle 2.11 recommends signed feeds for package (`.pkg`)
  updates and JavaScript in release notes; Parley ships a zipped `.app` and neither, so it is not
  required. If the feed is ever signed, the URL fix has to run BEFORE the signature (`sign_update` on
  the final XML), or every client rejects the feed. Checked on Sparkle 2.11.0 (2026-12-19): with an
  unsigned feed its `generate_appcast` writes the same appcast as 2.10.1's, signature included, and
  `verify-ed-signature` accepts its signatures.
- `CFBundleShortVersionString` comes from the tag (minus `v`); `CFBundleVersion` is the HEAD
  commit's committer timestamp (`git show -s --format=%ct HEAD`) — monotonic across branches, so a
  0.8.x hotfix never gets a lower build number than a 0.9.x release (#110).
