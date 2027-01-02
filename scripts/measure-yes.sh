#!/usr/bin/env bash
# measure-yes.sh 0.5b|3b
#
# The measurement of docs/gates/m4-tool-change-yes.md, out of a bundle of
# scripts/measure-bundle.py, under scripts/guarded-run.py: before and after,
# one behind the other, in one guarded run. Stopped in the middle, both count
# for nothing and the next start begins again. Writes below WORK only.
#
#   WORK=...      default: the directory the bundle is in
#   CPUS=0,1,4,6,7,10   SMP=...  guest CPUs, default 3 (0.5b) and 2 (3b)
#   MEM_MAX=...   GiB for everything together, default 4 (0.5b) and 7 (3b)
#   HTTP_PORT=18080  UPSTREAM_PORT=18198
#   REPEAT=3      rounds
#   DRY=1         a trial: one round of the old main tasks, never the phrases
#   READ_MIB_S=50 how fast the files are checked and read into memory first
#   GUARD="..."   more options for guarded-run.py
#   CUDA=0        3b without a GPU (trial)
set -euo pipefail
MODEL=${1:-}; case "$MODEL" in 0.5b|3b) ;; *) sed -n '2,/^set/{/^set/d;p;}' "$0"; exit 2 ;; esac
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(dirname "$HERE"); BUNDLE=$(dirname "$REPO")
export WORK=${WORK:-$(dirname "$BUNDLE")} HTTP_PORT=${HTTP_PORT:-18080} UPSTREAM_PORT=${UPSTREAM_PORT:-18198}
export CPUS=${CPUS:-0,1,4,6,7,10} REPEAT=${REPEAT:-3} DRY=${DRY:-} CUDA=${CUDA:-1} READ_MIB_S=${READ_MIB_S:-50}
if [ "$MODEL" = 0.5b ]; then SMP=${SMP:-3} MEM=2G MEM_MAX=${MEM_MAX:-4}; else SMP=${SMP:-2} MEM=1G MEM_MAX=${MEM_MAX:-7}; fi
export SMP MEM

# ---- the inner part, started by the guard
if [ "${2:-}" = --inside ]; then
  export PATH=$BUNDLE/bin:$PATH ACCEL=kvm CPU=host,+x2apic LLMOS_SNAPSHOT=1 HTTP_BIND=127.0.0.1
  unset LLMOS_QEMU_DOCKER
  NEW=$WORK/results/$MODEL.partial; rm -rf "$NEW"; mkdir -p "$NEW" "$WORK/log"
  # Also so that QEMU and llama.cpp find the models in the page cache: read
  # from a cold disk at full speed they raise the I/O pressure that stops us.
  SKIP=(); [ "$MODEL" = 3b ] || SKIP=(--skip llama/ --skip models/)
  python3 "$HERE/measure-bundle.py" check --out "$BUNDLE" --mib-s "$READ_MIB_S" --disk-share 4 "${SKIP[@]}"
  if [ -n "$DRY" ]; then T=(--repeat 1 --tasks main); else
    T=(--repeat "$REPEAT" --tasks unseen --phrases "$REPO/docs/gates/m4-tool-change-yes/phrases.json"); fi
  MODE=(builtin); export MODEL_IMG=$REPO/build/model.raw
  if [ "$MODEL" = 3b ]; then
    NGL=0
    if [ "$CUDA" = 1 ]; then
      NGL=99; export LLMOS_CUDA_DRIVER=$WORK/cuda-driver; mkdir -p "$LLMOS_CUDA_DRIVER"
      # Only the driver's libraries, never the directory they are in: the
      # bundle brings its own libc.
      /sbin/ldconfig -p | sed -n 's/.*(libc6,x86-64).* => //p' | grep -E '/lib(cuda|nvidia-[a-z0-9-]+|nvcuvid)\.so' |
        while read -r f; do ln -sfn "$f" "$LLMOS_CUDA_DRIVER/"; done
      [ -e "$LLMOS_CUDA_DRIVER/libcuda.so.1" ] || { echo "no libcuda.so.1 on this machine" >&2; exit 1; }
    fi
    "$BUNDLE/bin/llama-server" -m "$BUNDLE/models/qwen2.5-3b-instruct-q4_k_m.gguf" --jinja -c 4096 -ngl $NGL -t 2 \
      --alias qwen2.5-3b-instruct --host 127.0.0.1 --port "$UPSTREAM_PORT" > "$WORK/log/llama-server.log" 2>&1 &
    LLAMA=$!; trap 'kill $LLAMA 2>/dev/null || true' EXIT
    for _ in $(seq 180); do
      curl -fs -o /dev/null "http://127.0.0.1:$UPSTREAM_PORT/health" && break
      kill -0 $LLAMA || { tail -20 "$WORK/log/llama-server.log" >&2; exit 1; }
      sleep 1
    done
    # Falls back to the CPU without a word when the GPU cannot be used.
    if [ "$CUDA" = 1 ] && ! grep -Eq 'offloaded [1-9][0-9]*/[0-9]+ layers to GPU' "$WORK/log/llama-server.log"; then
      echo "the 3B is not on the GPU" >&2; exit 1; fi
    MODE=(gateway --upstream "http://10.0.2.2:$UPSTREAM_PORT/v1" --model qwen2.5-3b-instruct)
  fi
  for V in before after; do
    BUILD=build/$V python3 "$HERE/tool-change-test.py" "${MODE[@]}" --label "$V" "${T[@]}" --out "$NEW/$V.jsonl"
  done
  mv "$NEW" "$WORK/results/$MODEL-$(date +%Y%m%d-%H%M%S)${DRY:+-dry}"
  exit
fi

# ---- the guard
# One inference thread per guest CPU: the same for before and after.
GPU=(); [ "$MODEL" = 0.5b ] || [ "$CUDA" != 1 ] || GPU=(--gpu)
PORTS=(--port "$HTTP_PORT"); [ "$MODEL" = 0.5b ] || PORTS+=(--port "$UPSTREAM_PORT")
ENV=(); for v in WORK HTTP_PORT UPSTREAM_PORT CPUS REPEAT DRY CUDA SMP MEM READ_MIB_S; do ENV+=(--env "$v"); done
[ -w /dev/kvm ] || { echo "/dev/kvm is not writable for $(id -un)" >&2; exit 1; }
# shellcheck disable=SC2086
exec python3 "$HERE/guarded-run.py" --work "$WORK" --cpus "$CPUS" --mem-max-gib "$MEM_MAX" --disk-max-gib 30 \
  --load-max 10 --mem-available-min-gib 8 --psi-mem-max 1 --psi-io-max 10 --gpu-start-min-gib 4 --gpu-free-min-gib 1 \
  "${GPU[@]}" "${PORTS[@]}" "${ENV[@]}" --report "$WORK/guard-$MODEL.json" ${GUARD:-} -- "$HERE/measure-yes.sh" "$MODEL" --inside
