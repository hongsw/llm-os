#!/usr/bin/env python3
"""speed.py --label NAME --runs 3 -- <server command ...>

Starts a llama.cpp-style HTTP server (llama.cpp llama-server, bitnet.cpp's
llama-server, or mmfree-server.py here) from cold `--runs` times, and for each
run measures:

  load_s      process start -> GET /health answers 200 (model loaded)
  ttft_ms     client clock: POST /completion (stream) -> first token chunk
  decode_tps  generated tokens after the first / time from first to last chunk
  server_tps  the server's own timings.predicted_per_second, when it has them
  peak_rss_mb VmHWM of the server process after the request (Linux /proc)

The prompt is fixed (PROMPT below, plain text, no chat template, so a base
model gets the same input), temperature 0, 128 new tokens, EOS ignored.
The server must listen on --port. Prints one JSON line per run and a median
line, and appends them to --out. Standard library only.
"""
import argparse, json, os, statistics, subprocess, time, urllib.error, urllib.request

PROMPT = ("The following is a short explanation of how a computer boots, written for a curious "
          "teenager. When you press the power button, the first program that runs is")


def get(url, timeout=2):
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return r.status, r.read()


def vmhwm_kb(pid):
    best = 0
    for p in [pid] + children(pid):
        try:
            for line in open(f"/proc/{p}/status"):
                if line.startswith("VmHWM:"):
                    best = max(best, int(line.split()[1]))
        except OSError:
            pass
    return best


def children(pid):
    try:
        out = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
    except OSError:
        return []
    kids = [int(x) for x in out]
    return kids + [g for k in kids for g in children(k)]


def one(args, cmd):
    base = f"http://127.0.0.1:{args.port}"
    t0 = time.time()
    proc = subprocess.Popen(cmd, stdout=open(args.server_log, "a"), stderr=subprocess.STDOUT)
    load = None
    while time.time() - t0 < args.load_timeout:
        if proc.poll() is not None:
            raise SystemExit(f"server exited with {proc.returncode} before /health (see {args.server_log})")
        try:
            if get(base + "/health")[0] == 200:
                load = time.time() - t0
                break
        except urllib.error.HTTPError as e:
            if e.code == 500:  # mmfree-server.py: loading failed
                proc.kill()
                raise SystemExit("server reports a load error: " + e.read().decode(errors="replace")[-2000:])
        except Exception:
            pass
        time.sleep(0.05)
    if load is None:
        proc.kill()
        raise SystemExit("server never answered /health")
    body = {"prompt": PROMPT, "n_predict": args.n_predict, "temperature": 0, "stream": True,
            "ignore_eos": True, "cache_prompt": False, "top_k": 1}
    req = urllib.request.Request(base + "/completion", json.dumps(body).encode(), {"content-type": "application/json"})
    ts, n, timings, text = [], 0, {}, ""
    s0 = time.time()
    with urllib.request.urlopen(req, timeout=args.gen_timeout) as r:
        for raw in r:
            line = raw.decode(errors="replace").strip()
            if not line.startswith("data:"):
                continue
            d = json.loads(line[5:])
            if d.get("content"):
                ts.append(time.time())
                n += 1
                text += d["content"]
            if d.get("stop"):
                timings = d.get("timings") or {}
                tp = d.get("tokens_predicted")
                if tp:
                    n = tp
                break
    rss = vmhwm_kb(proc.pid)
    proc.terminate()
    try:
        proc.wait(15)
    except subprocess.TimeoutExpired:
        proc.kill()
    ttft = (ts[0] - s0) * 1000 if ts else None
    dec = (len(ts) - 1) / (ts[-1] - ts[0]) if len(ts) > 2 else None
    return {"label": args.label, "load_s": round(load, 2), "ttft_ms": round(ttft) if ttft else None,
            "decode_tps": round(dec, 2) if dec else None, "chunks": len(ts), "tokens": n,
            "server_tps": round(timings["predicted_per_second"], 2) if timings.get("predicted_per_second") else None,
            "prompt_tokens": timings.get("prompt_n"), "peak_rss_mb": round(rss / 1024, 1),
            "text_head": text[:120]}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--label", required=True)
    p.add_argument("--runs", type=int, default=3)
    p.add_argument("--port", type=int, default=8080)
    p.add_argument("--n-predict", type=int, default=128)
    p.add_argument("--load-timeout", type=int, default=900)
    p.add_argument("--gen-timeout", type=int, default=3600)
    p.add_argument("--out", default="speed.jsonl")
    p.add_argument("--server-log", default="server.log")
    p.add_argument("cmd", nargs=argparse.REMAINDER)
    args = p.parse_args()
    cmd = args.cmd[1:] if args.cmd and args.cmd[0] == "--" else args.cmd
    rows = []
    for i in range(args.runs):
        r = one(args, cmd)
        r["run"] = i + 1
        rows.append(r)
        print(json.dumps(r, ensure_ascii=False), flush=True)
        time.sleep(2)
    med = {"label": args.label, "median_of": len(rows)}
    for k in ("load_s", "ttft_ms", "decode_tps", "server_tps", "peak_rss_mb"):
        vals = [r[k] for r in rows if r.get(k) is not None]
        med[k] = statistics.median(vals) if vals else None
    print(json.dumps(med), flush=True)
    with open(args.out, "a") as f:
        for r in rows + [med]:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
