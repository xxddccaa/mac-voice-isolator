#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

output="$(mktemp -d)"
trap 'rm -rf "$output"' EXIT
sources=App/Sources/VoiceIsolator

cc -std=c11 -O2 -Wall -I App/Sources/CAudioIO/include \
  Tests/ring_test.c App/Sources/CAudioIO/CAudioIO.c \
  -framework AudioToolbox -o "$output/ring_test"
"$output/ring_test"

run_test() {
  local name="$1"
  shift
  swiftc "$@" "Tests/${name}_test.swift" -o "$output/$name"
  "$output/$name"
}

run_test voice_gate "$sources/VoiceGate.swift"
run_test voice_mode "$sources/VoiceMode.swift"
run_test noise_reduction "$sources/NoiseReduction.swift"
run_test dictation_timing "$sources/NoiseReduction.swift" "$sources/DictationTiming.swift"
run_test hands_free "$sources/VoiceGate.swift" "$sources/HandsFreeDictation.swift"
run_test wetype "$sources/WeTypeShortcut.swift" "$sources/AudioDevices.swift"
run_test stage_audition "$sources/VoiceMode.swift" "$sources/NoiseReduction.swift" "$sources/VoiceGate.swift" "$sources/StageAuditionCore.swift"
