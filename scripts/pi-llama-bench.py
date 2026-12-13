#!/usr/bin/env python3
"""Fixed-shape llama-cli micro benchmark for very small hosts (stdlib only).

Runs five short questions through one GGUF with a fixed number of output
tokens and prints prompt tok/s, generation tok/s, first-token latency and
peak RSS per run.  The same script is meant to run unchanged on the
Raspberry Pi and on the comparison host so the ratios are like-for-like.

    python3 pi-llama-bench.py --cli ./llama-cli --model model.gguf --threads 1
"""
import argparse
import json
import platform
import re
import resource
import statistics
import subprocess
import sys
import time

QUESTIONS = [
    "What is the capital of France?",
    "Explain what an operating system does in one sentence.",
    "List three primary colors.",
    "What is 12 times 8?",
    "Why is the sky blue?",
]
TEMPLATE = (
    "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n"
    "<|im_start|>user\n{q}<|im_end|>\n<|im_start|>assistant\n"
)
PROMPT_RE = re.compile(r"prompt eval time =\s*([\d.]+) ms /\s*(\d+) tokens")
EVAL_RE = re.compile(r"\beval time =\s*([\d.]+) ms /\s*(\d+) runs")
LOAD_RE = re.compile(r"load time =\s*([\d.]+) ms")


def run_one(args, question):
    cmd = [
        args.cli, "-m", args.model, "-p", TEMPLATE.format(q=question),
        "-n", str(args.tokens), "--ignore-eos", "--temp", "0", "-s", "1",
        "-t", str(args.threads), "-c", "512", "-ngl", "0",
        "--no-display-prompt",
    ]
    before = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    start = time.monotonic()
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
    first = proc.stdout.read(1)
    first_ms = (time.monotonic() - start) * 1000.0
    out = first + proc.stdout.read()
    err = proc.stderr.read().decode("utf-8", "replace")
    rc = proc.wait()
    wall_s = time.monotonic() - start
    # ru_maxrss of RUSAGE_CHILDREN is a running maximum over reaped children.
    rss = max(before, resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)
    rss_mib = rss / (1024.0 * 1024.0) if sys.platform == "darwin" else rss / 1024.0
    p, e, l = PROMPT_RE.search(err), EVAL_RE.search(err), LOAD_RE.search(err)
    if rc != 0 or not (p and e and l):
        sys.stderr.write(err[-2000:])
        raise SystemExit("FAIL llama-cli rc=%d (timings missing)" % rc)
    p_ms, p_n, e_ms, e_n = float(p.group(1)), int(p.group(2)), float(e.group(1)), int(e.group(2))
    return {
        "question": question,
        "prompt_tokens": p_n,
        "prompt_tok_s": round(p_n / (p_ms / 1000.0), 2),
        "gen_tokens": e_n,
        "gen_tok_s": round(e_n / (e_ms / 1000.0), 2),
        "load_ms": round(float(l.group(1)), 1),
        # warm: model already loaded -> prompt eval + one generated token
        "first_token_warm_ms": round(p_ms + e_ms / e_n, 1),
        # cold: process start (includes model load) -> first output byte
        "first_token_cold_ms": round(first_ms, 1),
        "wall_s": round(wall_s, 2),
        "max_rss_mib": round(rss_mib, 1),
        "output": out.decode("utf-8", "replace").strip()[:160],
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cli", required=True, help="path to llama-cli")
    ap.add_argument("--model", required=True, help="path to GGUF")
    ap.add_argument("--threads", type=int, default=1)
    ap.add_argument("--tokens", type=int, default=64, help="fixed output tokens (EOS ignored)")
    ap.add_argument("--json", help="write raw results to this file")
    args = ap.parse_args()

    print("HOST %s %s threads=%d tokens=%d" % (platform.node(), platform.machine(), args.threads, args.tokens), flush=True)
    rows = []
    for i, q in enumerate(QUESTIONS, 1):
        r = run_one(args, q)
        rows.append(r)
        print("Q%d prompt=%dtok %.2f tok/s | gen=%dtok %.2f tok/s | first warm=%.0fms cold=%.0fms | load=%.0fms | rss=%.1fMiB | wall=%.1fs"
              % (i, r["prompt_tokens"], r["prompt_tok_s"], r["gen_tokens"], r["gen_tok_s"],
                 r["first_token_warm_ms"], r["first_token_cold_ms"], r["load_ms"], r["max_rss_mib"], r["wall_s"]), flush=True)
    med = lambda k: statistics.median(r[k] for r in rows)
    summary = {k: med(k) for k in ("prompt_tok_s", "gen_tok_s", "first_token_warm_ms", "first_token_cold_ms")}
    summary["gen_tok_s_min"] = min(r["gen_tok_s"] for r in rows)
    summary["gen_tok_s_max"] = max(r["gen_tok_s"] for r in rows)
    summary["max_rss_mib"] = max(r["max_rss_mib"] for r in rows)
    print("MEDIAN prompt=%.2f tok/s gen=%.2f tok/s (min %.2f, max %.2f) first warm=%.0fms cold=%.0fms maxrss=%.1fMiB"
          % (summary["prompt_tok_s"], summary["gen_tok_s"], summary["gen_tok_s_min"], summary["gen_tok_s_max"],
             summary["first_token_warm_ms"], summary["first_token_cold_ms"], summary["max_rss_mib"]))
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"host": platform.node(), "machine": platform.machine(), "threads": args.threads,
                       "tokens": args.tokens, "runs": rows, "median": summary}, f, indent=2)
    print("PASS")


if __name__ == "__main__":
    main()
