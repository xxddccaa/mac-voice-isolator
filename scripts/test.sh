#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

output="$(mktemp -d)"
trap 'rm -rf "$output"' EXIT
core=App/Sources/VoiceIsolatorCore
app=App/Sources/VoiceIsolator

cc -std=c11 -O2 -Wall -I App/Sources/CAudioIO/include \
  Tests/ring_test.c App/Sources/CAudioIO/CAudioIO.c \
  -framework AudioToolbox -o "$output/ring_test"
"$output/ring_test"

# Run SwiftPM XCTest suite when full Xcode (with XCTest) is active.
dev_dir="$(xcode-select -p 2>/dev/null || true)"
if [[ -d "$dev_dir/Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework" ]]; then
  (cd App && swift test --filter VoiceIsolatorCoreTests)
fi

run_test() {
  local name="$1"
  shift
  swiftc "$@" "Tests/${name}_test.swift" -o "$output/$name"
  "$output/$name"
}

run_test core "$core"/*.swift
run_test voice_gate "$core/AudioDSP.swift" "$core/VoiceGate.swift"
run_test voice_mode "$core/VoiceMode.swift"
run_test noise_reduction "$core/NoiseReduction.swift"
run_test dictation_timing "$core/NoiseReduction.swift" "$core/DictationTiming.swift"
run_test hands_free "$core/AudioDSP.swift" "$core/VoiceGate.swift" "$core/HandsFreeDictation.swift"
run_test wetype "$app/WeTypeShortcut.swift" "$app/AudioDevices.swift"
run_test stage_audition "$core/AudioDSP.swift" "$core/VoiceMode.swift" "$core/NoiseReduction.swift" "$core/VoiceGate.swift" "$core/StageAuditionCore.swift"
