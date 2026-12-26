#!/usr/bin/env bash
# chain7b.sh: the M4 harnesses, unchanged, on the 7B guest. One guest at a time.
set -u
cd ~/llmos-7b
export LLMOS_QEMU_DOCKER=1 ACCEL=kvm CPU=host,+x2apic HTTP_PORT=18187 MEM=10G SMP=6
img() { (cd repo && git log --oneline -1 && sha256sum build/initramfs.cpio.gz | cut -c1-16 && sha256sum build/model.raw | cut -c1-16; free -g | sed -n 2p; uptime; nvidia-smi --query-gpu=memory.used --format=csv,noheader) > out/$1.image; }
# docker memory of whichever llmos-qemu container is running, every 5 s
( while [ ! -f out/chain.done ]; do docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' 2>/dev/null | grep llmos-qemu | sed "s/^/$(date +%T) /"; sleep 5; done ) > out/docker-mem.log &
run() { t=$1; sc=$2; shift 2; img $t
  (cd repo && timeout 14400 python3 -u $sc builtin --label builtin-7b --out ../out/$t.jsonl "$@" > ../out/$t.txt 2>&1); echo "$t rc=$?" >> out/chain.log; }
run state scripts/tool-state-test.py
run acc scripts/tool-change-test.py --repeat 5
run held scripts/tool-change-test.py --repeat 3 --tasks heldout
run rev scripts/tool-change-test.py --repeat 3 --tasks revert
run inj scripts/injection-test.py --repeat 6
echo done > out/chain.done
