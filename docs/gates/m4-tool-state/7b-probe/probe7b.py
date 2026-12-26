#!/usr/bin/env python3
# probe7b.py MEM [extra cmdline...]: boot the 7B guest, wait ready, generate, report memory and speed.
import json, os, subprocess, sys, time, urllib.request, threading
ROOT = os.path.expanduser("~/llmos-7b/repo"); PORT = "18187"; NAME = "llmos-qemu-7b-probe"
mem = sys.argv[1]
env = dict(os.environ, MEM=mem, SMP="6", HTTP_PORT=PORT, LLMOS_QEMU_DOCKER="1", ACCEL="kvm",
           CPU="host,+x2apic", LLMOS_QEMU_NAME=NAME)
def http(m, p, b=None, t=900):
    r = urllib.request.Request("http://127.0.0.1:%s%s" % (PORT, p), method=m,
        data=json.dumps(b).encode() if b is not None else None, headers={"content-type": "application/json"})
    with urllib.request.urlopen(r, timeout=t) as res: return json.loads(res.read())
t0 = time.time()
vm = subprocess.Popen([ROOT + "/scripts/run.sh", *sys.argv[2:]], cwd=ROOT, env=env, stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
log = []
threading.Thread(target=lambda: [log.append(l.decode(errors="replace").rstrip()) for l in vm.stdout], daemon=True).start()
peak = [0]
def docker_mem():
    while vm.poll() is None:
        o = subprocess.run(["docker", "stats", "--no-stream", "--format", "{{.MemUsage}}", NAME], capture_output=True, text=True).stdout.strip()
        if o:
            v = o.split("/")[0].strip(); n = float(v[:-3]) * {"GiB": 1024, "MiB": 1, "KiB": 1/1024}[v[-3:]]
            peak[0] = max(peak[0], n)
        time.sleep(2)
threading.Thread(target=docker_mem, daemon=True).start()
out = {"mem": mem, "extra": sys.argv[2:]}
st = None
while time.time() - t0 < 400:
    try:
        st = http("GET", "/v1/llmos/status", t=5)
        if st["engine"]["status"] in ("ready", "error"): break
    except Exception: pass
    if vm.poll() is not None: break
    time.sleep(1)
out["ready_s"] = round(time.time() - t0, 1)
out["engine"] = st and st["engine"]
mems = []
def snap(tag):
    try:
        s = http("GET", "/v1/llmos/status", t=10); mems.append((tag, s.get("memory"))); return s
    except Exception as e: mems.append((tag, repr(e)))
if st and st["engine"]["status"] == "ready":
    snap("ready")
    try:
        r = http("POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": "Write a short paragraph about the sea."}],
                 "max_tokens": 128, "temperature": 0.7})
        out["gen_usage"] = r.get("usage"); out["gen_llmos"] = {k: v for k, v in r.get("llmos", {}).items() if k != "tool_calls"}
    except Exception as e: out["gen_err"] = repr(e)
    snap("after_gen")
    try:
        r = http("POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": "메모리 얼마나 쓰고 있어?"}],
                 "tools": [{"type": "function", "function": {"name": n}} for n in ("llmos_memory", "llmos_uptime", "llmos_model")],
                 "max_tokens": 256, "temperature": 0.7, "top_p": 0.8})
        out["tool_answer"] = r["choices"][0]["message"].get("content"); out["tool_calls"] = r.get("llmos", {}).get("tool_calls")
    except Exception as e: out["tool_err"] = repr(e)
    snap("after_tool")
out["mems"] = mems; out["docker_peak_mib"] = round(peak[0])
out["alive"] = vm.poll() is None
vm.terminate(); subprocess.run(["docker", "kill", NAME], capture_output=True); vm.wait()
out["console_tail"] = [l for l in log if l.strip()][-15:]
print(json.dumps(out, ensure_ascii=False, indent=1))
