#!/bin/bash
# Fetches the on-device Kokoro-82M voice (sherpa-onnx runtime + int8 model) into Vendor/kokoro/{lib,include,model}.
# Vendor/ is git-ignored; scripts/build.sh enables Kokoro automatically when it exists.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
V="$ROOT/Vendor/kokoro"
SHERPA_VER="v1.13.8"
LIB_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/$SHERPA_VER/sherpa-onnx-$SHERPA_VER-osx-arm64-shared-lib.tar.bz2"
MODEL_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-int8-multi-lang-v1_0.tar.bz2"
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

if [ ! -f "$V/model/model.int8.onnx" ]; then
  M="$PROTO/dl-model-v1int8/kokoro-int8-multi-lang-v1_0"
  if [ ! -f "$M/model.int8.onnx" ]; then
    curl -L --fail -o "$WORK/model.tar.bz2" "$MODEL_URL"
    tar -xjf "$WORK/model.tar.bz2" -C "$WORK"; M="$WORK/kokoro-int8-multi-lang-v1_0"
  fi
  # Only what English needs (skip the Chinese dict/fst/lexicon files).
  cp "$M/model.int8.onnx" "$M/voices.bin" "$M/tokens.txt" "$V/model/"
  rm -rf "$V/model/espeak-ng-data"; cp -R "$M/espeak-ng-data" "$V/model/"
fi
du -sh "$V"/*
echo "Kokoro vendored in $V"
