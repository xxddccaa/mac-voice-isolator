#!/usr/bin/env bash
# Downloads everything the build needs. Run once; the app itself never goes online.
#   - libASPL (MIT), for the virtual microphone driver
#   - sherpa-onnx v2.0.3 static libraries for macOS arm64 (Apache-2.0)
#   - DPDFNet, VoxLock and CAM++ speaker verification models (Apache-2.0)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --with-lite ) ]]; then
  echo "Usage: $0 [--with-lite]" >&2
  exit 2
fi

SHERPA_VERSION="v2.0.3"
SHERPA_PKG="sherpa-onnx-${SHERPA_VERSION}-osx-arm64-static-no-tts-lib"
SHERPA_SHA="02d0059b66a8fcd20d711962943b37b59b499536077e6c3a42bb64c3d750455f"
MODELS_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/speech-enhancement-models"
DPDFNET_SHA="0b399f8a58dc4d70d8cd97541f5c39869406145193b957d00a03b66070944928"
VOXLOCK_SHA="bcb947f9e8676d3e963f6048b0088505c84f0843bfdc88cb26dde3264d81570b"
SPEAKER_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
SPEAKER_SHA="53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b"

TMP="$ROOT/.downloads"
mkdir -p "$TMP"

fetch() { # url dest sha256
  if [[ -f "$2" ]] && echo "$3  $2" | shasum -a 256 -c --status; then
    return
  fi
  echo "Downloading $(basename "$2")..."
  curl -fL --progress-bar -o "$2.part" "$1"
  echo "$3  $2.part" | shasum -a 256 -c --status || { echo "Checksum mismatch for $2"; exit 1; }
  mv "$2.part" "$2"
}

# libASPL
if [[ ! -f Vendor/libASPL/include/aspl/Driver.hpp ]]; then
  echo "Cloning libASPL..."
  mkdir -p Vendor
  git clone --quiet --depth 1 --branch v3.1.2 https://github.com/gavv/libASPL.git Vendor/libASPL
fi

# sherpa-onnx static libraries
if [[ ! -f App/Vendor/sherpa-onnx/lib/libsherpa-onnx-c-api.a ]]; then
  fetch "https://github.com/k2-fsa/sherpa-onnx/releases/download/${SHERPA_VERSION}/${SHERPA_PKG}.tar.bz2" \
        "$TMP/${SHERPA_PKG}.tar.bz2" "$SHERPA_SHA"
  tar -xjf "$TMP/${SHERPA_PKG}.tar.bz2" -C "$TMP"
  mkdir -p App/Vendor/sherpa-onnx
  rm -rf App/Vendor/sherpa-onnx/lib
  mv "$TMP/${SHERPA_PKG}/lib" App/Vendor/sherpa-onnx/lib
fi

# Models
mkdir -p App/Vendor/models/voxlock
fetch "$SPEAKER_URL" App/Vendor/models/speaker-campplus.onnx "$SPEAKER_SHA"
fetch "$MODELS_URL/dpdfnet2_48khz_hr.onnx" App/Vendor/models/dpdfnet2_48khz_hr.onnx "$DPDFNET_SHA"
if [[ ! -f App/Vendor/models/voxlock/chunk_int8.onnx ]]; then
  fetch "$MODELS_URL/sherpa-onnx-voxlock-int8.tar.bz2" "$TMP/sherpa-onnx-voxlock-int8.tar.bz2" "$VOXLOCK_SHA"
  tar -xjf "$TMP/sherpa-onnx-voxlock-int8.tar.bz2" -C "$TMP"
  cp "$TMP/sherpa-onnx-voxlock-int8/enroll.onnx" "$TMP/sherpa-onnx-voxlock-int8/chunk_int8.onnx" App/Vendor/models/voxlock/
fi

if [[ ${1:-} == --with-lite ]]; then
  lite=App/Vendor/models/lite
  x5="$TMP/x5-fd64x4-h128"
  x5_url="https://huggingface.co/YamiSukkehirho/voxlock-distill/resolve/5fe7d0f22e05d0dea42c1283dcecd426d847d497/x5-fd64x4-h128"
  mkdir -p "$lite" "$x5"
  fetch "$MODELS_URL/gtcrn_simple.onnx" "$lite/gtcrn_simple.onnx" \
    e77603ac0c23dac3227dd2d7135b3a585cbee2679048aecfa886657d3ae1b534
  fetch "https://huggingface.co/ldov/campplus-zh-en-onnx/resolve/caddac1b1c1abfbd7471b801162919a692a67b76/campplus_zh_en_fp16.onnx" \
    "$lite/campplus_zh_en_fp16.onnx" 62eb2d79d363c1fd5ee093a4b0dcb5470d5ad3b7452612b67cce9b89f36c8ef3
  check_x5() {
    shasum -a 256 -c --status <<EOF
65416b380d1724bfa7ee9ccde5ce80df90ddfb9cc0e22a9a34dd96ff2f08f2e1  $lite/enroll_fp16.onnx
3fe009c23ad9a1048b72985a0030f2c1b2df34c26a4bca34ad911642be63a4e8  $lite/chunk_q8_mask.onnx
EOF
  }
  if ! check_x5 2>/dev/null; then
    fetch "$x5_url/final/enroll_fp16.onnx" "$x5/enroll_fp16.onnx" \
      ad665314a5f983aec833155b9f4415de61e44a4c70f4d51f56402b52620147a6
    fetch "$x5_url/onnx/chunk_q8_mask.onnx" "$x5/chunk_q8_mask.onnx" \
      8716e9cfe89d92f57398c7b7fc1590f675dce67c676efca11bfd3736650698d3
    python3 tools/prepare_voxlock_x5.py "$x5" "$lite"
    check_x5
  fi
fi

echo "Dependencies ready."
