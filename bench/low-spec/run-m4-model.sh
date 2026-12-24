#!/bin/sh
# run-m4-model.sh qwen|bitnet|mmfree
# The model side of the M4 run, inside the llmos-lowspec container (2 CPUs /
# 3 GB): the model server on :8080 and toolshim.py on :8390 in front of it.
# The harness side (llm-os gateway on the host + scripts/tool-change-test.py)
# runs in another container: see run-m4.cmd.
set -u
M=/models; O=/out; T=2
case "$1" in
  qwen)   /src/llama.cpp/build/bin/llama-server -m $M/qwen2.5-0.5b-instruct-q4_k_m.gguf -t $T -tb $T -c 4096 -np 1 \
            --port 8080 --host 127.0.0.1 >$O/m4-server-$1.log 2>&1 & FMT=qwen ;;
  bitnet) /src/BitNet/build/bin/llama-server -m $M/bitnet-b1.58-2B-4T/ggml-model-i2_s.gguf -t $T -c 4096 -np 1 \
            --port 8080 --host 127.0.0.1 >$O/m4-server-$1.log 2>&1 & FMT=bitnet ;;
  mmfree) /venv/bin/python /bench/mmfree-server.py --model $M/MMfreeLM-370M --threads $T --cpu-patch >$O/m4-server-$1.log 2>&1 & FMT=plain ;;
esac
exec python3 /bench/toolshim.py --backend http://127.0.0.1:8080 --format $FMT --model "$1" --port 8390 --log $O/m4-shim-$1.jsonl
