#!/usr/bin/env bash
# kernel-compare.sh <kernel> <runs> [extra kernel args...]
#
# Boots the same initramfs + model volume with KERNEL=<kernel> <runs> times
# (scripts/boot-test.sh, built-in selftest) and prints one line per run:
#   kernel run init_s ready_s first_token_s done_s used_mb nonreclaim_mb rss_kb qemu_rss_mb
# Times are host seconds since QEMU was started (boot-test.sh's prefix), so
# they include firmware (SeaBIOS) and kernel boot. used = MemTotal-MemFree and
# nonreclaim = MemTotal-MemAvailable from the guest's last `LLMOS mem` line
# before `selftest done` (needs llmos.memlog, PR #31; "-" without it).
# qemu_rss = peak RSS of the host QEMU process, sampled every 0.2 s.
# Environment as scripts/run.sh (MEM, SMP, MODEL_IMG, HTTP_PORT, ...).
set -uo pipefail
cd "$(dirname "$0")/.."
K=$1; N=$2; shift 2
BUILD=${BUILD:-build}; PORT=${HTTP_PORT:-18190}
for i in $(seq 1 "$N"); do
  name=cmp-$K-${MEM:-2G}-$i
  ( peak=0
    while :; do
      r=$(ps -eo rss=,args= | awk -v p="hostfwd=tcp:127.0.0.1:$PORT-" '$2 ~ /qemu-system/ && index($0,p) {print $1; exit}')
      [ -n "$r" ] && [ "$r" -gt "$peak" ] && peak=$r && echo "$peak" > "$BUILD/logs/$name.qemu_rss"
      sleep 0.2
    done ) &
  sampler=$!
  KERNEL=$K HTTP_PORT=$PORT scripts/boot-test.sh "$name" "${TIMEOUT:-240}" "LLMOS selftest +done" \
    llmos.selftest=1 llmos.memlog=500 "$@"
  ok=$?
  kill $sampler 2>/dev/null; wait $sampler 2>/dev/null
  L=$BUILD/logs/$name.log
  t() { grep -am1 "$1" "$L" | awk '{print $1}'; }
  mem=$(awk '/LLMOS selftest +done/{exit} /LLMOS mem/{last=$0} END{print last}' "$L")
  kv() { echo "$mem" | tr ' ' '\n' | sed -n "s/^$1=//p"; }
  used=-; nonrec=-
  if [ -n "$mem" ]; then
    used=$(( ($(kv MemTotal) - $(kv MemFree)) / 1024 ))
    nonrec=$(( ($(kv MemTotal) - $(kv MemAvailable)) / 1024 ))
  fi
  rss=$(grep -aom1 'peak_rss_kb=[0-9]*' "$L" | cut -d= -f2)
  printf '%s %d ok=%d init=%s ready=%s first=%s done=%s used_mb=%s nonreclaim_mb=%s beam_peak_rss_kb=%s qemu_rss_mb=%s\n' \
    "$K" "$i" $((1-ok)) "$(t '\[init\] elixir_unikernel init')" "$(t 'LLMOS model_ready')" \
    "$(t 'LLMOS first_token')" "$(t 'LLMOS selftest *done')" "$used" "$nonrec" "${rss:--}" \
    "$(( $(cat "$BUILD/logs/$name.qemu_rss" 2>/dev/null || echo 0) / 1024 ))"
done
