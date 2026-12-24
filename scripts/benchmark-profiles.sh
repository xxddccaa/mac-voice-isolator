#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -ne 0 && $# -ne 2 && ! ( $# -eq 3 && ( $3 == --noise || $3 == --chains || $3 == --mixed ) ) ]]; then
  echo "Usage: $0 [threshold chunk_ms [--noise|--chains|--mixed]]" >&2
  exit 2
fi
[[ -d App/Vendor/models/lite ]] || { echo 'Run scripts/fetch-deps.sh --with-lite first.' >&2; exit 1; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

(cd App && swift build -c release --arch arm64 >&2)
bin="$(cd App && swift build -c release --arch arm64 --show-bin-path)"
runner=Tests/profile_benchmark.swift
if [[ ${1:-} == --office ]]; then runner=Tests/noise_comparison.swift; fi
swiftc -O -I "$bin/CAudioIO.build" -I "$bin/CSherpaOnnx.build" -I "$bin/Modules" \
  App/Sources/VoiceIsolator/{ModelFiles,VoiceEngineCache,Denoisers,SpeakerVerifier,Processor}.swift \
  "$runner" "$bin/CAudioIO.build/CAudioIO.c.o" "$bin/VoiceIsolatorCore.build"/*.o \
  App/Vendor/sherpa-onnx/lib/*.a -lc++ -framework AudioToolbox -framework AVFoundation \
  -framework CoreAudio -o "$work/benchmark"

if [[ ${1:-} == --office ]]; then
  "$work/benchmark" "$PWD/App/Vendor/models" "$2"
  exit 0
fi

synthesize() {
  say -v "$1" -o "$work/$2.wav" --file-format=WAVE --data-format=LEF32@48000 "$3"
}
synthesize Tingting reference '今天上午，我想把手头的工作整理一下。请先打开昨天的项目，检查有没有还没完成的任务。如果下午天气不错，我们可以去楼下走一走，回来再确认明天开会的时间和地点。'
synthesize Tingting target '七点出发，八点到站，九点开会。请把会议纪要发给研发部。'
synthesize 'Eddy (中文（中国大陆）)' other '工程师刚刚发了一封邮件，今天的计划有变动，请到接待室开会。'
"$work/benchmark" "$PWD/App/Vendor/models" "$work" "$@"
