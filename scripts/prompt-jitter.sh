#!/usr/bin/env bash
# prompt-jitter.sh <label> <runs> [extra kernel args...]
#
# Boots the same image <runs> times (scripts/boot-test.sh with KEEP=1 and the
# built-in selftest), then asks the same questions over the API and appends one
# JSON line per boot to $BUILD/logs/jitter-<label>.jsonl:
#   selftest  prompt_ms/gen_ms of the boot selftest (first request, 41 tokens)
#   q1 q2 q3  prompt_ms, reused_tokens, prompt_tokens, gen_ms of three API
#             questions (English, Korean, English again) sent one after another
#   host      load1, MemAvailable, and tid:last_cpu:cpu_ticks of the busy QEMU
#             threads (the vCPUs; QEMU runs without debug-threads names)
# Environment as scripts/run.sh (KERNEL, MEM, SMP, MODEL_IMG, HTTP_PORT, ...).
# I0 is the first run number (to interleave labels one boot at a time).
# PIN="a,b" pins the QEMU process to those host CPUs (taskset -a), WAIT_MB
# (default 4096) waits until the host has that much MemAvailable before each
# boot so the runs do not squeeze other work on a shared host.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
LABEL=$1; N=$2; shift 2
BUILD=${BUILD:-build}; PORT=${HTTP_PORT:-18190}; export HTTP_PORT=$PORT
OUT=$BUILD/logs/jitter-$LABEL.jsonl; mkdir -p "$BUILD/logs"
ask() { # <content> -> one JSON object with the llmos stats
  curl -s -m 120 "http://127.0.0.1:$PORT/v1/chat/completions" -H 'content-type: application/json' \
    -d "$(python3 -c 'import json,sys; print(json.dumps({"model":"llmos","temperature":0,"max_tokens":24,"messages":[{"role":"user","content":sys.argv[1]}]}))' "$1")"
}
qemu_pid() { pgrep -f "hostfwd=tcp:127.0.0.1:$PORT-" | while read -r p; do
  [ "$(cat /proc/$p/comm 2>/dev/null)" = qemu-system-x86 ] && echo "$p"; done | head -1; }
I0=${I0:-1}
for i in $(seq "$I0" $((I0 + N - 1))); do
  while [ "$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)" -lt "${WAIT_MB:-4096}" ]; do sleep 30; done
  name=jit-$LABEL-$i
  pre_load=$(cut -d' ' -f1 /proc/loadavg); pre_avail=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)
  ( for _ in $(seq 1 100); do p=$(qemu_pid); [ -n "$p" ] && { [ -n "${PIN:-}" ] && taskset -a -p -c "$PIN" "$p" >/dev/null; echo "$p" > "$BUILD/logs/$name.qpid"; exit; }; sleep 0.1; done ) &
  KEEP=1 scripts/boot-test.sh "$name" "${TIMEOUT:-240}" "LLMOS selftest +done" llmos.selftest=1 "$@"
  ok=$?
  wait
  r1='{}'; r2='{}'; r3='{}'; cpus=-
  if [ $ok -eq 0 ]; then
    r1=$(ask "What is the capital of France? Answer in one short sentence.")
    r2=$(ask "한국의 수도는 어디인가요? 한 문장으로 답하세요.")
    r3=$(ask "What is the capital of France? Answer in one short sentence.")
    p=$(cat "$BUILD/logs/$name.qpid" 2>/dev/null)
    [ -n "$p" ] && cpus=$(for t in /proc/$p/task/*; do awk '{c=$14+$15; if (c>50) printf "%s:%d:%d ", $1, $39, c}' $t/stat; done)
  fi
  scripts/boot-test.sh --stop "$name"
  python3 - "$BUILD/logs/$name.log" "$LABEL" "$i" "$ok" "$pre_load" "$pre_avail" "$cpus" "$r1" "$r2" "$r3" >> "$OUT" <<'PY'
import json, re, sys
log, label, i, ok, load, avail, cpus = sys.argv[1:8]
lines = open(log, errors="replace").read().splitlines()
def kv(line):
    return {k: v for k, v in re.findall(r"(\w+)=(\S+)", line)} if line else {}
def entry(pat):  # an LLMOS line plus its indented continuation lines
    for n, l in enumerate(lines):
        if re.search(pat, l):
            out = [l]
            for c in lines[n + 1:]:
                if re.match(r"^\s*[0-9.]+ {10,}\S", c): out.append(c)
                else: break
            return " ".join(out)
    return ""
done = entry(r"LLMOS selftest +done"); ready = entry(r"LLMOS model_ready")
st = kv(done); rd = kv(ready)
def q(raw):
    try: d = json.loads(raw)
    except Exception: return {"error": raw[:200]}
    s = d.get("llmos") or d.get("usage", {}).get("llmos") or {}
    keys = ("prompt_ms", "gen_ms", "prompt_tokens", "reused_tokens", "completion_tokens")
    out = {k: s.get(k) for k in keys}
    if not any(out.values()): out["raw"] = raw[:300]
    return out
row = {"label": label, "run": int(i), "ok": ok == "0", "host_load1": float(load), "host_avail_mb": int(avail),
       "qemu_threads_cpu": cpus.strip(), "load_ms": rd.get("load_ms"),
       "selftest": {k: st.get(k) for k in ("prompt_tokens", "prompt_ms", "gen_ms", "gen_tps")},
       "q1": q(sys.argv[8]), "q2": q(sys.argv[9]), "q3": q(sys.argv[10])}
print(json.dumps(row, ensure_ascii=False))
PY
  tail -1 "$OUT"
done
