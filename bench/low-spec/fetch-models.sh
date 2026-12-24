#!/bin/sh
# fetch-models.sh [dir]  (default /models)
# Downloads the three models at pinned Hugging Face revisions and checks the
# big files' SHA256 (values from the Hub's LFS metadata on 2026-12-24, and
# models/SHA256SUMS for the 0.5B). Weights stay out of the repository.
set -eu
D=${1:-/models}; HF=${HF_ENDPOINT:-https://huggingface.co}
mkdir -p "$D"
get() { # name url sha256
  if [ ! -s "$D/$1" ]; then mkdir -p "$(dirname "$D/$1")"; curl -fL --retry 3 -o "$D/$1.part" "$2" && mv "$D/$1.part" "$D/$1"; fi
  if [ -n "${3:-}" ]; then echo "$3  $D/$1" | sha256sum -c -; fi
}
get qwen2.5-0.5b-instruct-q4_k_m.gguf \
  "$HF/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/9217f5db79a29953eb74d5343926648285ec7e67/qwen2.5-0.5b-instruct-q4_k_m.gguf" \
  74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db
get bitnet-b1.58-2B-4T/ggml-model-i2_s.gguf \
  "$HF/microsoft/bitnet-b1.58-2B-4T-gguf/resolve/a1f2f1c765812aa8af3f6eda4a313707064bba15/ggml-model-i2_s.gguf" \
  4221b252fdd5fd25e15847adfeb5ee88886506ba50b8a34548374492884c2162
R=4c799d7e1fcc66093a27acf36ab2faffd8bb9626
for f in config.json generation_config.json special_tokens_map.json tokenizer.json tokenizer_config.json; do
  get "MMfreeLM-370M/$f" "$HF/ridger/MMfreeLM-370M/resolve/$R/$f"
done
get MMfreeLM-370M/model.safetensors "$HF/ridger/MMfreeLM-370M/resolve/$R/model.safetensors"
ls -l "$D" "$D"/*/
