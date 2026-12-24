#!/bin/sh
# run-speed.sh: speed table rows for the two llama.cpp-family servers.
# Run inside the llmos-lowspec container with 2 CPUs / 3 GB (see Dockerfile).
set -u
M=/models; O=/out; T=2
nproc; cat /sys/fs/cgroup/cpu.max /sys/fs/cgroup/memory.max 2>/dev/null; grep -o -m1 'avx512[a-z]*\|avx2' /proc/cpuinfo | sort -u
ls -l $M/qwen2.5-0.5b-instruct-q4_k_m.gguf $M/bitnet-b1.58-2B-4T/ggml-model-i2_s.gguf
python3 /bench/speed.py --label qwen0.5b-llamacpp --out $O/speed.jsonl --server-log $O/server-qwen.log -- \
  /src/llama.cpp/build/bin/llama-server -m $M/qwen2.5-0.5b-instruct-q4_k_m.gguf -t $T -tb $T -c 4096 -np 1 --port 8080 --host 127.0.0.1
python3 /bench/speed.py --label bitnet2b-bitnetcpp --out $O/speed.jsonl --server-log $O/server-bitnet.log -- \
  /src/BitNet/build/bin/llama-server -m $M/bitnet-b1.58-2B-4T/ggml-model-i2_s.gguf -t $T -c 4096 -np 1 --port 8080 --host 127.0.0.1
echo SPEED_DONE
