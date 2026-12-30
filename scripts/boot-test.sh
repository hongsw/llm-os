#!/usr/bin/env bash
# boot-test.sh <name> <timeout-seconds> <stop-regex> [extra kernel args...]
#
# Boots the image with scripts/run.sh (same environment variables), prefixes
# every console line with the seconds since QEMU was started, and stops the VM
# when <stop-regex> appears or the timeout expires. The log is
# build/logs/<name>.log; exit status 0 only if the regex was seen.
# With KEEP=1 the VM is left running after the regex matched (for HTTP tests);
# stop it with: scripts/boot-test.sh --stop <name>
set -uo pipefail
cd "$(dirname "$0")/.."
BUILD=${BUILD:-build}; LOGS=$BUILD/logs; mkdir -p "$LOGS"
stop_vm() { # <name>
  docker kill "llmos-qemu-$1" >/dev/null 2>&1
  [ -f "$LOGS/$1.pid" ] && pkill -TERM -g "$(cat "$LOGS/$1.pid")" 2>/dev/null
  rm -f "$LOGS/$1.pid"
}
if [ "${1:-}" = --stop ]; then stop_vm "$2"; exit 0; fi
NAME=$1; TIMEOUT=$2; STOP=$3; shift 3
LOG=$LOGS/$NAME.log; : > "$LOG"
stop_vm "$NAME"
export LLMOS_QEMU_NAME=llmos-qemu-$NAME
[ -n "${API_KEY:-}" ] || export NO_KEY=1  # its callers use the API without a key, on 127.0.0.1
# setsid: its own process group, so a host QEMU can be killed as a group.
# The sleep keeps QEMU's stdin open (EOF on the serial console confuses IEx).
setsid sh -c 'sleep 100000 | scripts/run.sh "$@" 2>&1 | perl -MTime::HiRes=time -ne '\''BEGIN{$t=time;$|=1} s/\e\[[0-9;?]*[A-Za-z]//g; s/\r//g; printf "%8.3f %s", time-$t, $_'\''' _ "$@" > "$LOG" 2>/dev/null </dev/null &
echo $! > "$LOGS/$NAME.pid"
ok=1
for _ in $(seq 1 $((TIMEOUT * 5))); do
  sleep 0.2
  if grep -aqE "$STOP" "$LOG"; then ok=0; break; fi
  grep -aqiE 'Kernel panic|Uncaught panic|Crash dump is being written|beam.smp killed by|\[init\] rebooting' "$LOG" && break
done
sleep 0.5
[ "${KEEP:-0}" = 1 ] && [ $ok -eq 0 ] || stop_vm "$NAME"
exit $ok
