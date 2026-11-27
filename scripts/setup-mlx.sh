#!/bin/bash
# Sets up the MLX voice helper environment (Qwen3-TTS 0.6B + Phonon 31M) in Vendor/mlx-venv (git-ignored)
# and pre-downloads the two models into the shared Hugging Face cache (~/.cache/huggingface). Idempotent.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENV="$ROOT/Vendor/mlx-venv"
MLX_AUDIO_VER="0.6.8"
QWEN_REPO="mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit"
PHONON_REPO="gradium/phonon-31m-en"

# Needs Python 3.10-3.12 on Apple silicon (mlx wheels). Prefer 3.12.
find_python() {
  local c
  for c in python3.12 /Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12 /opt/homebrew/bin/python3.12 \
           python3.11 /opt/homebrew/bin/python3.11 python3.10 /opt/homebrew/bin/python3.10 python3; do
    if command -v "$c" >/dev/null 2>&1; then
      if "$c" -c 'import sys; sys.exit(0 if (3,10) <= sys.version_info[:2] <= (3,12) else 1)' 2>/dev/null; then
        command -v "$c"; return 0
      fi
    fi
  done
  return 1
}

if [ -x "$VENV/bin/python" ] && ! "$VENV/bin/python" -c 'import sys; sys.exit(0 if (3,10) <= sys.version_info[:2] <= (3,12) else 1)' 2>/dev/null; then
  echo "existing venv has an unsupported Python; recreating"; rm -rf "$VENV"
fi
if [ ! -x "$VENV/bin/python" ]; then
  PY="$(find_python)" || { echo "error: need Python 3.10-3.12 (e.g. brew install python@3.12)" >&2; exit 1; }
  echo "creating venv with $PY ($("$PY" -V))"
  "$PY" -m venv "$VENV"
fi

PIP="$VENV/bin/python -m pip"
if ! "$VENV/bin/python" -c "import importlib.metadata as m,sys; sys.exit(0 if m.version('mlx-audio')=='$MLX_AUDIO_VER' else 1)" 2>/dev/null; then
  # Pinned versions known to work together (mlx-audio extras 'tts' pulls what Qwen3-TTS/Phonon need; torch is not required).
  $PIP install --quiet --upgrade pip
  $PIP install --quiet "mlx-audio[tts]==$MLX_AUDIO_VER" "mlx==0.32.5" "numpy==2.5.5" "transformers==5.24.1" "huggingface_hub==2.5.0" "soundfile==0.14.0"
fi

# Pre-download only the two models (reuses the HF cache if already there).
"$VENV/bin/python" - <<PY
from huggingface_hub import snapshot_download
for repo, pats in (("$QWEN_REPO", None), ("$PHONON_REPO", ["*.json","*.safetensors","tokenizer*","*.model","LICENSE"])):
    p = snapshot_download(repo, allow_patterns=pats)
    print("model ready:", repo, "->", p)
PY
# Phonon voice catalogue index + the two voices the app uses (others are fetched on demand).
"$VENV/bin/python" - <<PY
import json
from huggingface_hub import hf_hub_download
idx = {}
for line in open(hf_hub_download("gradium/phonon-voices", "voices.jsonl")):
    d = json.loads(line); idx[d["name"].lower()] = d["filename"]
for n in ("easton", "bryony"):
    print("voice ready:", n, hf_hub_download("gradium/phonon-voices", idx[n]))
PY
du -sh "$VENV"
echo "MLX voice environment ready: $VENV"
