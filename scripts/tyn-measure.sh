#!/usr/bin/env bash
# tyn-measure.sh <runs> [extra kernel args...]
#
# Boots the Tyn image (scripts/run-tyn.sh, built-in selftest) <runs> times and
# prints one line per run:
#   run healthz_s listening_s ready_s first_token_s done_s gen_tps mmap_mib brk_mib qemu_rss_mib chat
# Times are host seconds since QEMU was started. healthz = first HTTP 200 from
# GET /healthz through the forwarded port (polled every 0.05 s); the others are
# the serial lines LLMOS listening / model_ready / first_token / selftest done.
# mmap_mib = user memory Tyn has handed out (MMAP_NEXT - 1 GiB, read from guest
# RAM through the QEMU monitor; Tyn never takes it back), brk_mib = brk heap.
# qemu_rss = peak RSS of the host QEMU process. With CHAT=1 scripts/chat-test.py
# (three turns, recall check; STREAM=0 without SSE) runs against the guest after
# the selftest, stopped after CHAT_TIMEOUT seconds (default 180; a hung guest = FAIL).
# Environment as scripts/run-tyn.sh (MEM, SMP, HTTP_PORT, BUILD).
set -uo pipefail
cd "$(dirname "$0")/.."
N=$1; shift
BUILD=${BUILD:-build}; PORT=${HTTP_PORT:-18190}; MON=${MON_PORT:-$((PORT + 1))}
LOGS=$BUILD/logs; mkdir -p "$LOGS"
K=$BUILD/tyn/tyn-kernel
sym() { nm "$K" | awk -v s="$1" '$3 ~ s {print "0x"$1; exit}'; }
A_MMAP=$(sym 'syscall9MMAP_NEXT$'); A_BRK=$(sym 'syscall7BRK_TOP'); A_BRKB=$(sym 'syscall8BRK_BASE$')
peek() { # <addr> -> decimal u64 at guest physical addr (identity-mapped)
  local h; h=$( (echo "xp /1gx $1"; sleep 0.5) | socat - "TCP:127.0.0.1:$MON" 2>/dev/null | tr -d '\r' |
    awk -F': ' '/^0*[0-9a-f]+: 0x/ {print $2; exit}')
  [ -n "$h" ] && echo $((h))
}
for i in $(seq 1 "$N"); do
  name=tyn-run-$i; L=$LOGS/$name.log; : > "$L"
  t0=$(date +%s.%N)
  # Own process group (setsid), so the whole pipeline can be stopped at the end.
  # The sleep keeps QEMU's stdin open.
  QEMU_EXTRA="-monitor tcp:127.0.0.1:$MON,server,nowait" LLMOS_QEMU_NAME=llmos-qemu-$name HTTP_PORT=$PORT \
  setsid sh -c 'sleep 100000 | scripts/run-tyn.sh llmos.selftest=1 "$@" 2>&1 |
    perl -MTime::HiRes=time -ne '"'"'BEGIN{$t=time;$|=1} s/\e\[[0-9;?]*[A-Za-z]//g; s/\r//g; printf "%8.3f %s", time-$t, $_'"'"'' _ "$@" > "$L" 2>&1 < /dev/null &
  pg=$!
  hz=-; peak=0
  for _ in $(seq 1 $((${TIMEOUT:-240} * 20))); do
    if [ "$hz" = - ] && curl -sf -m 0.2 -o /dev/null "http://127.0.0.1:$PORT/healthz" 2>/dev/null; then
      hz=$(echo "$(date +%s.%N) - $t0" | bc | awk '{printf "%.2f", $1}')
    fi
    r=$(ps -eo rss=,args= | awk -v p="hostfwd=tcp:127.0.0.1:$PORT-" '$2 ~ /qemu-system/ && index($0,p) {print $1; exit}')
    [ -n "$r" ] && [ "$r" -gt "$peak" ] && peak=$r
    grep -aqE 'LLMOS selftest +(done|failed|skipped)|#GP|#PF|#UD|panic' "$L" && break
    sleep 0.05
  done
  mm=$(peek "$A_MMAP"); bt=$(peek "$A_BRK"); bb=$(peek "$A_BRKB")
  chat=-
  if [ "${CHAT:-0}" = 1 ] && grep -aqE 'selftest +done' "$L"; then
    timeout "${CHAT_TIMEOUT:-180}" python3 -u scripts/chat-test.py "http://127.0.0.1:$PORT" > "$LOGS/$name.chat" 2>&1 \
      && chat=ok || chat=FAIL
    r=$(ps -eo rss=,args= | awk -v p="hostfwd=tcp:127.0.0.1:$PORT-" '$2 ~ /qemu-system/ && index($0,p) {print $1; exit}')
    [ -n "$r" ] && [ "$r" -gt "$peak" ] && peak=$r
  fi
  docker kill "llmos-qemu-$name" >/dev/null 2>&1; pkill -TERM -g "$pg" 2>/dev/null; sleep 1
  t() { grep -am1 "$1" "$L" | awk '{print $1}'; }
  tps=$(grep -aom1 'gen_tps=[0-9.]*' "$L" | cut -d= -f2)
  mib() { [ -n "$1" ] && echo $(( ($1 - $2) / 1048576 )) || echo -; }
  printf 'run=%d healthz=%s listening=%s ready=%s first=%s done=%s gen_tps=%s mmap_mib=%s brk_mib=%s qemu_rss_mib=%s chat=%s\n' \
    "$i" "$hz" "$(t 'LLMOS listening')" "$(t 'LLMOS model_ready')" "$(t 'LLMOS first_token')" \
    "$(t 'LLMOS selftest *done')" "${tps:--}" "$(mib "$mm" 1073741824)" "$(mib "$bt" "${bb:-0}")" \
    "$((peak / 1024))" "$chat"
done
