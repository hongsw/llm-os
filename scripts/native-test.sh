#!/usr/bin/env bash
# native-test.sh [work-dir]       (default build/native-test)
#
# Host tests of native/llama_shim (*_test.cpp) against the llama.cpp commit
# the image is built with (LLAMA_CPP_REF in builder/Dockerfile). Linux only:
# thread_placement.h uses sched_getcpu. No model: the vocabulary is one of
# llama.cpp's own test files. The llama.cpp build is kept in work-dir.
set -euo pipefail
cd "$(dirname "$0")/.."
W=${1:-build/native-test}; SHIM=$PWD/native/llama_shim
pin() { sed -n "s/^ARG $1=//p" builder/Dockerfile; }
REF=$(pin LLAMA_CPP_REF); L=$W/llama.cpp-$REF
if [ ! -f "$L/.built" ]; then
  rm -rf "$L"; mkdir -p "$L"
  git -C "$L" init -q
  git -C "$L" fetch -q --depth 1 "$(pin LLAMA_CPP_REPO)" "$REF"
  git -C "$L" checkout -q FETCH_HEAD
  # Shared CI caches must run on different runner CPU generations.
  # These vocabulary/thread tests do not need ISA-specific inference kernels.
  cmake -S "$L" -B "$L/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DGGML_OPENMP=OFF -DGGML_CCACHE=OFF \
    -DGGML_NATIVE=OFF -DGGML_AVX=OFF -DGGML_AVX2=OFF -DGGML_FMA=OFF -DGGML_F16C=OFF -DGGML_AVX512=OFF \
    -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_SERVER=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_OPENSSL=OFF >"$W/cmake.log" 2>&1 || { tail -40 "$W/cmake.log"; exit 1; }
  cmake --build "$L/build" -j"${JOBS:-4}" --target llama >"$W/build.log" 2>&1 || { tail -60 "$W/build.log"; exit 1; }
  touch "$L/.built"
fi
L=$(cd "$L" && pwd)
status=0
for t in prompt_tokens thread_placement; do
  echo "== $t"
  c++ -std=c++17 -Wall -I"$L/include" -I"$L/ggml/include" "$SHIM/${t}_test.cpp" -o "$W/${t}_test" \
    -L"$L/build/bin" -lllama -lggml -lggml-cpu -lggml-base -lpthread -Wl,-rpath,"$L/build/bin"
  args=(); [ "$t" != prompt_tokens ] || args=("$L/models/ggml-vocab-qwen2.gguf")
  "$W/${t}_test" ${args[@]+"${args[@]}"} || { echo "FAILED: $t" >&2; status=1; }
done
exit $status
