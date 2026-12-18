#!/usr/bin/env bash
# setup.sh [work-dir]     (default: ~/llmos-voice)
#
# Puts everything the voice round-trip experiment needs under one directory, at
# pinned revisions: a Python virtualenv, the speech models and the recordings.
# Needs uv, curl and ffmpeg on the host; no root, no system packages. Nothing
# here is ever committed: the repository only has the list of recordings.
#
#   recordings  Common Voice 22.0 Korean (CC0-1.0), Hugging Face mirror
#   ASR (CPU)   SenseVoiceSmall int8 ONNX (FunASR model license 1.1)
#   ASR (GPU)   whisper-large-v3-turbo, CTranslate2 (MIT)
#   VAD         Silero VAD (MIT)
#   TTS (CPU)   Supertonic 2 (model OpenRAIL-M, code MIT)
set -euo pipefail
W=$(mkdir -p "${1:-$HOME/llmos-voice}" && cd "${1:-$HOME/llmos-voice}" && pwd)
HF=${HF_ENDPOINT:-https://huggingface.co}
export UV_CACHE_DIR=$W/cache/uv UV_PYTHON_INSTALL_DIR=$W/cache/python
CV=$HF/datasets/fsicoli/common_voice_22_0/resolve/ae911de250fe9375d08e2daa2105b671d659d446
SV=$HF/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/2365baeacb507f821a0c8120fcee3d484dba7a07
WH=$HF/deepdml/faster-whisper-large-v3-turbo-ct2/resolve/4df90f75321148c3a29a9e2351b7ddf8f5b115a8
ST=$HF/Supertone/supertonic-2/resolve/75e6727618a02f323c720cba9478152d4bc16ca4
get() { # <file under $W> <url>
  [ -s "$W/$1" ] && return
  mkdir -p "$(dirname "$W/$1")"
  curl -fsSL --retry 3 -o "$W/$1.part" "$2" && mv "$W/$1.part" "$W/$1" && echo "fetched $1"
}
venv() {
  [ -x "$W/venv/bin/python" ] || uv venv -q --python 3.12 "$W/venv"
  uv pip install -q --python "$W/venv/bin/python" numpy==2.2.6 soundfile==0.13.1 \
    sherpa-onnx==2.0.4 faster-whisper==1.2.1 supertonic==1.3.1 \
    nvidia-cublas-cu12 nvidia-cudnn-cu12==9.*
  echo "venv ready"
}
pids=()
venv & pids+=($!)
for s in train dev test; do get "data/cv/$s.tar" "$CV/audio/ko/$s/ko_${s}_0.tar" & pids+=($!); done
for t in validated train dev test clip_durations; do get "data/cv/$t.tsv" "$CV/transcript/ko/$t.tsv" & pids+=($!); done
for f in model.int8.onnx tokens.txt LICENSE; do get "models/sensevoice/$f" "$SV/$f" & pids+=($!); done
for f in config.json model.bin preprocessor_config.json tokenizer.json vocabulary.json; do get "models/whisper-turbo/$f" "$WH/$f" & pids+=($!); done
for f in config.json LICENSE onnx/duration_predictor.onnx onnx/text_encoder.onnx onnx/tts.json onnx/unicode_indexer.json \
  onnx/vector_estimator.onnx onnx/vocoder.onnx voice_styles/F1.json; do get "models/supertonic-2/$f" "$ST/$f" & pids+=($!); done
get models/silero_vad.onnx https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx & pids+=($!)
for p in "${pids[@]}"; do wait "$p"; done
# The archives are data from the network: unpack into a directory of their own.
mkdir -p "$W/data/cv/clips"
for s in train dev test; do tar -xf "$W/data/cv/$s.tar" -C "$W/data/cv/clips" --strip-components=1 --no-same-owner; done
echo "ready: $W ($(find "$W/data/cv/clips" -name '*.mp3' | wc -l) clips)"
