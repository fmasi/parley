#!/bin/bash
# Memory fit (docs/benchmarks/memory-fit.md): run the whole pipeline (ASR + diarization + VAD) headless on the public
# AMI fixture, once per `diarization_compute_units` value, and measure each run with scripts/memory-fit.py.
#
#   scripts/memory-fit.sh <Parley binary> <out dir> [summary file]
#
# The binary is a RELEASE build (`python3 scripts/dev.py --build` makes dist/Parley.app; a debug build allocates
# differently, gotcha 84). Never a real recording: the input is the AMI fixture (scripts/fetch-diarization-fixtures.sh).
# Runs in a throwaway home (scripts/test-home.sh, created and checked in statements of their own, #313), so the CLI's
# config.json and anything it writes stay out of the real ~/Library/Application Support/Parley. The model cache is the
# one thing the throwaway home takes from the real one (cloned locally, linked on CI), so `download-models --asr` fills
# the real cache on a cold runner.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/.." && pwd)

bin="${1:?usage: memory-fit.sh <Parley binary> <out dir> [summary file]}"
out="${2:?usage: memory-fit.sh <Parley binary> <out dir> [summary file]}"
summary="${3:-}"
[ -x "$bin" ] || { echo "memory-fit.sh: $bin is not an executable" >&2; exit 1; }
fixture="$root/fixtures/diarization/ES2004a.Mix-Headset.wav"
[ -f "$fixture" ] || bash "$here/fetch-diarization-fixtures.sh"
mkdir -p "$out"
out=$(cd "$out" && pwd)

home=$(bash "$here/test-home.sh")
# shellcheck disable=SC2329 # invoked by the EXIT trap
remove_home() { local status=$?; bash "$here/test-home.sh" --remove "$home"; exit "$status"; }
trap remove_home EXIT
bash "$here/test-home.sh" --check "$home"
export CFFIXED_USER_HOME="$home"

"$bin" download-models --asr

config_dir="$home/Library/Application Support/Parley"
mkdir -p "$config_dir"
summary_args=()
[ -z "$summary" ] || summary_args=(--summary "$summary")
status=0
for units in all neural_engine; do
  # The keys Config requires, plus the two this run is about; everything else takes its default.
  cat > "$config_dir/config.json" <<JSON
{
  "recording_directory": "$home/Documents/Recordings",
  "silence_timeout_minutes": 5,
  "silence_detection_enabled": true,
  "output_format": "json",
  "launch_on_startup": false,
  "suppress_capture_warning": false,
  "engine": "fluid_audio",
  "diarization_compute_units": "$units"
}
JSON
  python3 "$here/memory-fit.py" --label "compute-units-$units" --expect-units "$units" --out-dir "$out" ${summary_args[@]+"${summary_args[@]}"} -- \
    "$bin" transcribe -i "$fixture" --output-dir "$out/transcript-$units" -f json || status=$?
done
exit "$status"
