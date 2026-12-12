#!/usr/bin/env bash
# fetch-model.sh [0.5b|7b] [dir]     (default: 0.5b into build/models,
#                                     7b into build/models-7b)
# Downloads a model from Hugging Face at a pinned revision and checks it
# against models/SHA256SUMS. Weights are never committed to this repo.
#
#   0.5b  Qwen2.5-0.5B-Instruct, GGUF Q4_K_M (Apache-2.0), 398 MB
#           https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF
#         + tokenizer.json from https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct
#           (only the candle backend needs it; llama.cpp uses the GGUF's own)
#   7b    Qwen2.5-7B-Instruct, GGUF Q4_K_M (Apache-2.0), 4.68 GB, single file
#           https://huggingface.co/bartowski/Qwen2.5-7B-Instruct-GGUF
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WHICH=${1:-0.5b}
HF=${HF_ENDPOINT:-https://huggingface.co}
get() { # <file> <url>
  [ -s "$DIR/$1" ] || { echo "fetch $1"; curl -fL --retry 3 -C - -o "$DIR/$1.part" "$2" && mv "$DIR/$1.part" "$DIR/$1"; }
}
case $WHICH in
  0.5b)
    DIR=${2:-$ROOT/build/models}; mkdir -p "$DIR"
    get qwen2.5-0.5b-instruct-q4_k_m.gguf "$HF/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/9217f5db79a29953eb74d5343926648285ec7e67/qwen2.5-0.5b-instruct-q4_k_m.gguf"
    get tokenizer.json "$HF/Qwen/Qwen2.5-0.5B-Instruct/resolve/7ae557604adf67be50417f59c2c2f167def9a775/tokenizer.json" ;;
  7b)
    DIR=${2:-$ROOT/build/models-7b}; mkdir -p "$DIR"
    get Qwen2.5-7B-Instruct-Q4_K_M.gguf "$HF/bartowski/Qwen2.5-7B-Instruct-GGUF/resolve/8911e8a47f92bac19d6f5c64a2e2095bd2f7d031/Qwen2.5-7B-Instruct-Q4_K_M.gguf" ;;
  *) echo "usage: $0 [0.5b|7b] [dir]" >&2; exit 2 ;;
esac
(cd "$DIR" && sha256sum -c --ignore-missing "$ROOT/models/SHA256SUMS")
