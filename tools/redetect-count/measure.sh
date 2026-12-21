#!/usr/bin/env bash
# The measurement behind re-detect's regrouping at a stated count (#407): SpeakerCountRescue's speech
# floor and likeness limit, on public audio only. Fetches the AMI headset files of the meetings it
# mixes (about 240 MB, from the corpus's mirror, each checked against the SHA-256 pinned in
# scripts/speaker-calibration-fixtures.tsv), then runs the env-gated suite
# SwiftTests/TranscriberTests/RedetectCountMeasurementTests.swift, which prints the table in
# docs/parameters.md ("Re-detect at a stated count") and writes it to <folder>/results/redetect-count.md.
#
#   tools/redetect-count/measure.sh [folder]     default folder: fixtures/speaker-calibration (git-ignored,
#                                                 shared with the speaker-memory calibration)
#
# PARLEY_REDETECT_MEETINGS picks the meetings (default ES2004a,IS1009a; each must be in the manifest).
# Local only, never a CI step: it needs the diarization models and takes about half an hour.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MANIFEST="$ROOT/scripts/speaker-calibration-fixtures.tsv"
MIRROR="https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus"
DIR="${1:-$ROOT/fixtures/speaker-calibration}"
MEETINGS="${PARLEY_REDETECT_MEETINGS:-ES2004a,IS1009a}"
mkdir -p "$DIR"
DIR="$(cd "$DIR" && pwd)"

failed=0
IFS=',' read -r -a meetings <<< "$MEETINGS"
for meeting in "${meetings[@]}"; do
    for channel in 0 1 2 3; do
        name="$meeting.Headset-$channel.wav"
        sha="$(/usr/bin/awk -F'\t' -v f="$name" '$1 == f { print $7 }' "$MANIFEST")"
        if [[ -z "$sha" || "$sha" == "-" ]]; then
            echo "error: $name has no pinned SHA-256 in $MANIFEST" >&2
            failed=1
            continue
        fi
        if [[ ! -f "$DIR/$name" ]]; then
            echo "==> Fetching $name ..."
            if ! curl -fL --connect-timeout 20 --max-time 900 --retry 2 --retry-delay 3 -sS \
                    -o "$DIR/$name.part" "$MIRROR/$meeting/audio/$name"; then
                rm -f "$DIR/$name.part"
                echo "error: could not download $name (network?)" >&2
                failed=1
                continue
            fi
            mv "$DIR/$name.part" "$DIR/$name"
        fi
        if [[ "$(shasum -a 256 "$DIR/$name" | awk '{print $1}')" != "$sha" ]]; then
            echo "error: $name failed its integrity check; remove it and run again" >&2
            failed=1
        fi
    done
done
[[ "$failed" == 0 ]] || exit 1

cd "$ROOT"
PARLEY_REDETECT_MEASUREMENT="$DIR" PARLEY_REDETECT_MEETINGS="$MEETINGS" \
    bash scripts/swift-test.sh RedetectCountMeasurement
