#!/usr/bin/env bash
# Fetch the public audio the speaker-memory calibration runs on (docs/specs/speaker-memory.md §6):
# per-person close-talk headset files of the AMI Meeting Corpus, from the University of Edinburgh's
# mirror, and the corpus's manual annotations (who speaks when). About 3.3 GB in 84 files plus a
# 22 MB archive, into fixtures/speaker-calibration/ (git-ignored).
#
#   scripts/fetch-speaker-calibration-fixtures.sh          fetch what is missing, verify every SHA-256
#   scripts/fetch-speaker-calibration-fixtures.sh --pin    also write the SHA-256 of a row that has none
#                                                          ("-") into the manifest: the first fetch only
#
# Not a CI step: the calibration suite is local and env-gated
# (PARLEY_SPEAKER_CALIBRATION=fixtures/speaker-calibration bash scripts/swift-test.sh SpeakerMemoryCalibration).
# The manifest (scripts/speaker-calibration-fixtures.tsv) names each file's meeting, channel and the
# corpus's global speaker id; a file that does not match its pinned SHA-256 is refused, so a truncated
# download can never pass as a voice that does not match.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MANIFEST="$ROOT/scripts/speaker-calibration-fixtures.tsv"
DIR="$ROOT/fixtures/speaker-calibration"
MIRROR="https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus"
PIN=0
[[ "${1:-}" == "--pin" ]] && PIN=1
mkdir -p "$DIR"

sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }

failed=0
pins="$(mktemp "${TMPDIR:-/tmp}/speaker-calibration-pins.XXXXXX")"
trap 'rm -f "$pins"' EXIT
# Columns: file, set, meeting, session, channel, speaker, sha256 (the suite reads the others).
while IFS=$'\t' read -r name _ meeting _ _ _ sha; do
    [[ -z "$name" || "$name" == \#* ]] && continue
    url="$MIRROR/$meeting/audio/$name"
    if [[ ! -f "$DIR/$name" ]]; then
        echo "==> Fetching $name ..."
        # Bounded, as fetch-diarization-fixtures.sh: a stalled server must not hold the run forever.
        if ! curl -fL --connect-timeout 20 --max-time 900 --retry 2 --retry-delay 3 -sS \
                -o "$DIR/$name.part" "$url"; then
            rm -f "$DIR/$name.part"
            echo "error: could not download $name (network?): $url" >&2
            failed=1
            continue
        fi
        mv "$DIR/$name.part" "$DIR/$name"
    fi
    actual="$(sha_of "$DIR/$name")"
    if [[ "$sha" == "-" ]]; then
        if [[ "$PIN" == 1 ]]; then
            printf '%s\t%s\n' "$name" "$actual" >> "$pins"
            echo "    pinning $name $actual"
        else
            echo "error: $name has no pinned SHA-256 in the manifest (run with --pin once, then review the diff)" >&2
            failed=1
        fi
    elif [[ "$actual" != "$sha" ]]; then
        echo "error: $name failed its integrity check (corrupt or truncated download); remove it and fetch again" >&2
        echo "       expected $sha" >&2
        echo "       actual   $actual" >&2
        failed=1
    fi
done < "$MANIFEST"

if [[ -s "$pins" ]]; then
    # Write each new SHA-256 into its row's last field (a file name is unique in the manifest).
    /usr/bin/awk -F'\t' -v OFS='\t' 'NR == FNR { sha[$1] = $2; next } ($1 in sha) { $7 = sha[$1] } { print }' \
        "$pins" "$MANIFEST" > "$MANIFEST.tmp"
    mv "$MANIFEST.tmp" "$MANIFEST"
    echo "==> Pinned $(wc -l < "$pins" | tr -d ' ') SHA-256 values in $MANIFEST: review the diff."
fi

# The corpus's own annotations (22 MB, CC BY 4.0): who is on which channel (corpusResources/meetings.xml,
# which the suite checks every manifest row against) and when each person speaks (segments/). The
# calibration takes a speaker's lines from the segments: a headset also carries its neighbours.
ANNOTATIONS_URL="https://groups.inf.ed.ac.uk/ami/AMICorpusAnnotations/ami_public_manual_1.6.2.zip"
ANNOTATIONS_SHA="b56e5babb2496b8795deeeda7e71178d7fbc9963f94276cf2a3f4b56ebbc9f9d"
ANNOTATIONS="$DIR/annotations"
if [[ ! -f "$ANNOTATIONS/corpusResources/meetings.xml" || ! -d "$ANNOTATIONS/segments" ]]; then
    zip="$DIR/ami_public_manual_1.6.2.zip"
    if [[ ! -f "$zip" ]]; then
        echo "==> Fetching the corpus annotations ..."
        if ! curl -fL --connect-timeout 20 --max-time 900 --retry 2 --retry-delay 3 -sS -o "$zip.part" "$ANNOTATIONS_URL"; then
            rm -f "$zip.part"
            echo "error: could not download the annotations (network?): $ANNOTATIONS_URL" >&2
            failed=1
        else
            mv "$zip.part" "$zip"
        fi
    fi
    if [[ -f "$zip" ]]; then
        actual="$(sha_of "$zip")"
        if [[ "$actual" != "$ANNOTATIONS_SHA" ]]; then
            echo "error: the annotations archive failed its integrity check; remove $zip and fetch again" >&2
            echo "       expected $ANNOTATIONS_SHA" >&2
            echo "       actual   $actual" >&2
            failed=1
        else
            rm -rf "$ANNOTATIONS.part"
            mkdir -p "$ANNOTATIONS.part"
            # Only the two folders read; data, never run.
            /usr/bin/unzip -q -o "$zip" 'segments/*' 'corpusResources/meetings.xml' -d "$ANNOTATIONS.part"
            rm -rf "$ANNOTATIONS"
            mv "$ANNOTATIONS.part" "$ANNOTATIONS"
        fi
    fi
fi

if [[ "$failed" != 0 ]]; then
    echo "==> Incomplete: see the errors above." >&2
    exit 1
fi
echo "==> Done. Fixtures in $DIR"
echo "    Run: PARLEY_SPEAKER_CALIBRATION=\"$DIR\" bash scripts/swift-test.sh SpeakerMemoryCalibration"
