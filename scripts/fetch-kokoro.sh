#!/bin/bash
# Fetches the on-device Kokoro-82M voice (sherpa-onnx runtime + fp32 model, falling back to int8) into Vendor/kokoro/{lib,include,model}.
# Vendor/ is git-ignored; scripts/build.sh enables Kokoro automatically when it exists.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
V="$ROOT/Vendor/kokoro"
SHERPA_VER="v1.13.8"
LIB_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/$SHERPA_VER/sherpa-onnx-$SHERPA_VER-osx-arm64-shared-lib.tar.bz2"
REL="https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models"
# fp32 has audibly less background hiss than int8 (and runs faster on Apple silicon) but is ~325 MB instead of ~114 MB.
# Optional: a local folder with already-downloaded files, to skip the downloads.
PROTO="${READALOUD_KOKORO_PROTO:-/nonexistent}"

mkdir -p "$V/lib" "$V/include" "$V/model"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

if [ ! -f "$V/lib/libsherpa-onnx-c-api.dylib" ]; then
  L="$PROTO/dl-lib-1138/sherpa-onnx-$SHERPA_VER-osx-arm64-shared-lib/lib"
  if [ -f "$L/libsherpa-onnx-c-api.dylib" ]; then cp "$L"/libsherpa-onnx-c-api.dylib "$L"/libonnxruntime.dylib "$V/lib/"
  else
    curl -L --fail -o "$WORK/lib.tar.bz2" "$LIB_URL"
    tar -xjf "$WORK/lib.tar.bz2" -C "$WORK"
    cp "$WORK"/sherpa-onnx-*/lib/libsherpa-onnx-c-api.dylib "$WORK"/sherpa-onnx-*/lib/libonnxruntime.dylib "$V/lib/"
  fi
fi

if [ ! -f "$V/include/c-api.h" ]; then
  if [ -f "$PROTO/src1138/c-api.h" ]; then cp "$PROTO/src1138/c-api.h" "$V/include/"
  else curl -L --fail -o "$V/include/c-api.h" "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/$SHERPA_VER/sherpa-onnx/c-api/c-api.h"; fi
fi

# fetch_model <package-name> <model-file>: downloads (or reuses a prototype copy) and installs it into $V/model.
fetch_model() {
  local pkg="$1" file="$2" M
  case "$pkg" in kokoro-multi-lang-v1_0) M="$PROTO/dl-fp32/$pkg" ;; *) M="$PROTO/dl-model-v1int8/$pkg" ;; esac
  if [ ! -f "$M/$file" ]; then
    curl -L --fail -o "$WORK/model.tar.bz2" "$REL/$pkg.tar.bz2" || return 1
    tar -xjf "$WORK/model.tar.bz2" -C "$WORK"; M="$WORK/$pkg"
  fi
  # Only what English needs (skip the Chinese dict/fst/lexicon files). voices.bin/tokens.txt are identical across both packages.
  cp "$M/$file" "$M/voices.bin" "$M/tokens.txt" "$V/model/"
  rm -rf "$V/model/espeak-ng-data"; cp -R "$M/espeak-ng-data" "$V/model/"
}

if [ ! -f "$V/model/model.onnx" ]; then
  if fetch_model kokoro-multi-lang-v1_0 model.onnx; then rm -f "$V/model/model.int8.onnx"
  elif [ ! -f "$V/model/model.int8.onnx" ]; then
    echo "fp32 model download failed; falling back to int8"
    fetch_model kokoro-int8-multi-lang-v1_0 model.int8.onnx
  fi
fi
du -sh "$V"/*
echo "Kokoro vendored in $V"
