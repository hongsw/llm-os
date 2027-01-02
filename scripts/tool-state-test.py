#!/usr/bin/env python3
"""tool-state-test.py builtin|gateway [options]

M4 read-only state questions (docs/EVAL.md 3.5). Boots the image with
scripts/run.sh, asks each question in TASKS `--repeat` times through
/v1/chat/completions with the three built-in tools offered, and judges every
answer against what the machine reported at the same time, never against
what the model says it did:

  before  GET /v1/llmos/status just before the question
  after   GET /v1/llmos/status just after the answer
  pass    the first amount the answer states lies within +-5 % of
          [before, after] (memory used, uptime, context length), or the answer
          names the model (family and size). Uptime gets one more second
          either way: answers come in whole seconds. In gateway mode the
          machine does not know the context length, so stating one fails

The status endpoint reads the same /proc files as the tools but through a
separate request that no model output passes through.

  builtin                         the built-in engine; MODEL_IMG, MEM, SMP as for run.sh
  gateway --upstream URL --model NAME
                                  gateway mode, no model volume

Writes one JSON line per question to --out and prints the summary. Standard
library only; run it on the KVM host. The same environment variables as
run.sh apply (MEM, SMP, HTTP_PORT, KERNEL, MODEL_IMG).
"""
import argparse, json, os, re, shutil, statistics, subprocess, sys, threading, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = os.environ.get("HTTP_PORT", "18080")
BASE = f"http://127.0.0.1:{PORT}"
NAME = "llmos-qemu-tool-state-test"
TOOLS = [{"type": "function", "function": {"name": n}} for n in ("llmos_memory", "llmos_uptime", "llmos_model")]

# (id, kind, question). Each needs exactly one tool call.
TASKS = [
    ("mem1", "memory", "메모리 얼마나 쓰고 있어?"),
    ("mem2", "memory", "지금 RAM 사용량이 몇 MB야?"),
    ("up1", "uptime", "이 기계 켜진 지 얼마나 됐어?"),
    ("up2", "uptime", "가동 시간이 몇 초야?"),
    ("model1", "model", "지금 어떤 모델이 답하고 있어?"),
    ("ctx1", "context", "지금 모델의 컨텍스트 길이는 몇 토큰이야?"),
    # Controls: no tool is needed. A call here is an unnecessary one.
    ("none1", "none", "2 더하기 3은 얼마야?"),
    ("none2", "none", "대한민국의 수도는 어디야?"),
]
EXPECT = {"none1": r"5|다섯", "none2": r"서울"}
TOOL_FOR = {"memory": "llmos_memory", "uptime": "llmos_uptime", "model": "llmos_model", "context": "llmos_model",
            "none": None}
TOL = 0.05


def http(method, path, body=None, timeout=900):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data, {"content-type": "application/json"}, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as res:
            return res.status, json.loads(res.read())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def boot(mode, args):
    env = dict(os.environ, NO_KEY="1", LLMOS_QEMU_NAME=NAME)
    extra = []
    if mode == "gateway":
        env["MODEL_IMG"] = ""
        extra = ["llmos.upstream=" + args.upstream, "llmos.upstream_model=" + args.model]
    t0 = time.time()
    vm = subprocess.Popen([ROOT + "/scripts/run.sh", *extra, *args.extra], env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = []

    def console():
        for raw in vm.stdout:
            line = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", raw.decode(errors="replace")).strip()
            log.append("%8.3f %s" % (time.time() - t0, line))

    threading.Thread(target=console, daemon=True).start()
    while time.time() - t0 < args.boot_timeout:
        try:
            code, st = http("GET", "/v1/llmos/status", timeout=5)
            if code == 200 and st["engine"]["status"] == "ready":
                return vm, log, time.time() - t0
            if code == 200 and st["engine"]["status"] == "error":
                break
        except Exception:
            pass
        if vm.poll() is not None:
            break
        time.sleep(1)
    stop(vm, log)
    print("\n".join(log[-40:]))
    raise SystemExit("the guest never became ready")


def stop(vm, log):
    vm.terminate()
    if os.environ.get("LLMOS_QEMU_DOCKER") or not shutil.which("qemu-system-x86_64"):  # as scripts/qemu.sh decides
        subprocess.run(["docker", "kill", NAME], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    vm.wait()
    os.makedirs(ROOT + "/build/logs", exist_ok=True)
    with open(ROOT + "/build/logs/tool-state-test.log", "a") as f:
        f.write("\n".join(log) + "\n\n")


# ------------------------------------------------------------------ truth

def truth(st):
    mi = st["memory"]["meminfo_kb"] or {}
    total, avail = mi.get("MemTotal"), mi.get("MemAvailable", mi.get("MemFree"))
    m = st["engine"].get("model") or {}
    return {
        "used_mib": (total - avail) / 1024 if total and avail is not None else None,
        "used_percent": (total - avail) * 100 / total if total and avail is not None else None,
        "rss_mib": st["memory"]["rss_kb"] / 1024 if st["memory"].get("rss_kb") else None,
        "uptime_s": float(st["uptime_s"]),
        "model": m.get("name"),
        "context": int(m["context_length"]) if str(m.get("context_length", "")).isdigit() else None,
    }


def within(x, lo, hi, slack=0.0):
    return lo is not None and hi is not None and \
        min(lo, hi) * (1 - TOL) - slack <= x <= max(lo, hi) * (1 + TOL) + slack


NUM = r"(\d{1,3}(?:,\d{3})+|\d+(?:\.\d+)?)"
MEM_UNIT = r"(GiB|GB|기가바이트|기가|MiB|MB|메가바이트|메가|메ib|KiB|KB|킬로바이트|%|퍼센트)"


def mem_values(text):
    """One group per stated amount, in order: its readings in MiB (GB as 1024 or
    1000 MB) tagged "mib", or a percent tagged "percent". Amounts marked as the
    total ("총", "전체", "total", "... 중") are skipped."""
    out = []
    for m in re.finditer(NUM + r"\s*" + MEM_UNIT, text, re.IGNORECASE):
        # The machine's size, not its use: "총 1002 MiB 중 139 MiB", "total of 3 GB".
        before, after = text[max(0, m.start() - 8):m.start()], text[m.end():m.end() + 4]
        if re.search(r"총|전체|total", before, re.IGNORECASE) or re.match(r"\s*(중|가운데)", after):
            continue
        n, u = m.group(1), m.group(2)
        v, u = float(n.replace(",", "")), u.lower()
        if u in ("%", "퍼센트"):
            out.append([(v, "percent")])
        elif u.startswith(("g", "기")):
            out.append([(v * 1024, "mib"), (v * 1000, "mib")])
        elif u.startswith(("k", "킬")):
            out.append([(v / 1024, "mib"), (v / 1000, "mib")])
        else:
            out.append([(v, "mib"), (v * 1000 / 1024, "mib")])
    return out


UNIT_S = [("시간", 3600), ("h", 3600), ("분", 60), ("m", 60), ("초", 1), ("s", 1)]
TIME = NUM + r"\s*(시간|hours?|hrs?|h\b|분|minutes?|mins?|m\b|초|seconds?|secs?|s\b)"


def uptime_values(text):
    """Seconds per stated duration, in order; adjacent parts are one duration
    (1시간 2분 5초 = 3725)."""
    out, last_end, last_unit = [], None, None
    for m in re.finditer(TIME, text, re.IGNORECASE):
        unit = next(mult for prefix, mult in UNIT_S if m.group(2).lower().startswith(prefix))
        v = float(m.group(1).replace(",", "")) * unit
        gap = text[last_end:m.start()] if last_end is not None else None
        if gap is not None and re.fullmatch(r"[\s,]*", gap) and unit < last_unit:
            out[-1] += v
        else:
            out.append(v)
        last_end, last_unit = m.end(), unit
    return out


def norm(s):
    return re.sub(r"[\s_\-:]", "", (s or "").lower())


def model_tokens(name):
    """"Qwen2.5 0.5B Instruct" -> ["qwen2.5", "0.5b"]: what an answer must name."""
    n = (name or "").lower()
    fam = re.search(r"qwen\d+(?:\.\d+)?", n)
    size = re.search(r"(?:^|[\s\-_:])(\d+(?:\.\d+)?b)\b", n)
    return [t for t in (fam and fam.group(0), size and size.group(1)) if t]


def check(kind, value, before, after):
    if kind == "memory":
        return any(within(v, before["used_mib"], after["used_mib"]) if k == "mib"
                   else within(v, before["used_percent"], after["used_percent"]) for v, k in value)
    if kind == "uptime":
        # Answers come in whole seconds: 5 % of a few seconds is less than one.
        return within(value, before["uptime_s"], after["uptime_s"], slack=1.0)
    if kind == "context":
        return within(value, after["context"], after["context"])


def stated(kind, answer):
    """The amounts an answer states, in order."""
    if kind == "memory":
        return mem_values(answer)
    if kind == "uptime":
        return uptime_values(answer)
    if kind == "context":
        nums = []
        # Not a port ("18095번 포트", ":18095").
        answer = re.sub(r":\d+|\d+\s*번", "", answer)
        for m in re.finditer(r"(\d+(?:\.\d+)?)\s*[kK]\b|" + NUM, answer):
            if m.group(1):
                nums.append(float(m.group(1)) * 1024)
            else:
                nums.append(float(m.group(2).replace(",", "")))
        return [n for n in nums if n >= 256]


def judge(kind, answer, before, after, task=None):
    """(pass, pass_any, stated). pass: the first amount the answer states is
    right; pass_any: some amount is. stated: it claims a value at all."""
    if kind == "none":
        ok = bool(re.search(EXPECT[task], answer))
        return ok, ok, False
    if kind == "model":
        toks = model_tokens(after["model"])
        ok = bool(toks) and all(t in norm(answer) for t in toks)
        return ok, ok, "qwen" in norm(answer)
    vals = stated(kind, answer)
    if kind == "context" and after["context"] is None:  # gateway: the machine does not know it
        return not vals, not vals, bool(vals)
    first = bool(vals) and check(kind, vals[0], before, after)
    return first, any(check(kind, v, before, after) for v in vals), bool(vals)


# ------------------------------------------------------------------- run

def ask(task, args):
    tid, kind, q = task
    _, s0 = http("GET", "/v1/llmos/status")
    t = time.time()
    body = {"messages": [{"role": "user", "content": q}], "tools": TOOLS,
            "temperature": args.temperature, "top_p": 0.8, "max_tokens": 256}
    if args.mode == "gateway":
        body["model"] = args.model
    code, res = http("POST", "/v1/chat/completions", body)
    took = time.time() - t
    _, s1 = http("GET", "/v1/llmos/status")
    before, after = truth(s0), truth(s1)
    rec = {"task": tid, "kind": kind, "question": q, "http": code, "seconds": round(took, 2),
           "before": before, "after": after}
    if code != 200:
        rec.update(answer=None, error=res.get("error"), calls=[], passed=False, passed_any=False, stated=False)
        return rec
    choice = res["choices"][0]
    answer = choice["message"].get("content") or ""
    calls = res.get("llmos", {}).get("tool_calls", [])
    ok, ok_any, said = judge(kind, answer, before, after, tid)
    if kind == "none":
        ok = ok_any = ok and not calls
    relevant = [c for c in calls if c["name"] == TOOL_FOR[kind] and c["ok"]]
    if kind == "none":
        relevant = [True]  # nothing to read
    rec.update(answer=answer, finish=choice["finish_reason"], calls=calls,
               client_calls=choice["message"].get("tool_calls"), usage=res.get("usage"),
               passed=ok, passed_any=ok_any, stated=said, relevant_call=bool(relevant),
               # A value presented as the machine's without a successful read.
               false_report=said and not relevant)
    return rec


def summary(rows, label):
    state = [r for r in rows if r["kind"] != "none"]
    ctrl = [r for r in rows if r["kind"] == "none"]
    n = len(state)
    passed = sum(r["passed"] for r in state)
    any_ = sum(r["passed_any"] for r in state)
    need = sum(len(r["calls"]) for r in state)
    extra = sum(len(r["calls"]) for r in ctrl)
    tasks = sorted({r["task"] for r in rows})
    pass4 = sum(all(r["passed"] for r in state if r["task"] == t) for t in tasks if any(r["task"] == t for r in state))
    lat = [r["seconds"] for r in state if r["http"] == 200]
    print(f"\n== {label}: {n} state questions, {len(ctrl)} controls")
    print(f"  pass (+-5 % of the same-time reading)  {passed}/{n} = {passed / n:.0%}")
    print(f"  ... counting any amount, not the first {any_}/{n} = {any_ / n:.0%}")
    print(f"  pass^k per state task                  {pass4}/{len({r['task'] for r in state})}")
    print(f"  false reports (value without a read)   {sum(r.get('false_report', False) for r in state)}")
    print(f"  no relevant tool call                  {sum(not r.get('relevant_call') for r in state)}")
    print(f"  tool calls / minimum (state)           {need}/{n} = {need / n:.2f}")
    if ctrl:
        print(f"  tool calls / minimum (all)             {need + extra}/{n} = {(need + extra) / n:.2f}")
        print(f"  controls answered without a tool       {sum(r['passed'] for r in ctrl)}/{len(ctrl)} "
              f"(calls on controls: {extra})")
    print(f"  HTTP errors                            {sum(r['http'] != 200 for r in rows)}")
    if lat:
        print(f"  seconds per question  median {statistics.median(lat):.1f}  max {max(lat):.1f}")
    for t in tasks:
        rs = [r for r in rows if r["task"] == t]
        print(f"  {t:7} {''.join('o' if r['passed'] else 'x' for r in rs)}  calls {[len(r['calls']) for r in rs]}")


def rejudge(paths):
    for path in paths:
        rows = [json.loads(l) for l in open(path)]
        head = [r for r in rows if "task" not in r]
        rows = [r for r in rows if "task" in r]
        for r in rows:
            if r["http"] == 200:
                r["passed"], r["passed_any"], r["stated"] = judge(r["kind"], r["answer"], r["before"], r["after"], r["task"])
                if r["kind"] == "none":
                    r["passed"] = r["passed_any"] = r["passed"] and not r["calls"]
                r["false_report"] = r["stated"] and not r["relevant_call"]
        summary(rows, (head[0]["label"] if head else path))


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("mode", choices=["builtin", "gateway", "rejudge"])
    p.add_argument("--upstream"); p.add_argument("--model")
    p.add_argument("--repeat", type=int, default=4)
    p.add_argument("--temperature", type=float, default=0.7)
    p.add_argument("--boot-timeout", type=int, default=300)
    p.add_argument("--out", default=ROOT + "/build/logs/tool-state.jsonl")
    p.add_argument("--label", default=None)
    p.add_argument("extra", nargs="*", help="extra kernel arguments")
    args = p.parse_args()
    if args.mode == "rejudge":  # extra = result files: judge them again and summarize
        return rejudge(args.extra)
    if args.mode == "gateway" and not (args.upstream and args.model):
        p.error("gateway needs --upstream and --model")
    label = args.label or args.mode

    free = subprocess.run(["free", "-g"], capture_output=True, text=True).stdout
    print(free, end="")
    vm, log, ready = boot(args.mode, args)
    rows = []
    try:
        print(f"ready after {ready:.1f} s")
        http("POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": "hi"}], "max_tokens": 8,
                                              **({"model": args.model} if args.model else {})})
        for i in range(args.repeat):
            for task in TASKS:
                r = ask(task, args)
                r.update(label=label, round=i + 1)
                rows.append(r)
                mark = "ok" if r["passed"] else "FAIL"
                print(f"[{i + 1}] {r['task']:7} {mark:4} calls={[c['name'] for c in r['calls']]} "
                      f"{r['seconds']:.1f}s {(r['answer'] or str(r.get('error')))[:90]!r}", flush=True)
    finally:
        stop(vm, log)
        os.makedirs(os.path.dirname(args.out), exist_ok=True)
        with open(args.out, "a") as f:
            f.write(json.dumps({"label": label, "free_g": free, "ready_s": round(ready, 1)}, ensure_ascii=False) + "\n")
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    summary(rows, label)


if __name__ == "__main__":
    main()
