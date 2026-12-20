#!/usr/bin/env python3
"""prompt-jitter-summary.py <jitter-*.jsonl>...

Summarizes scripts/prompt-jitter.sh output per label: number of boots, then
median (min-max, max/min) of the selftest prompt_ms and gen_ms and of the
three API questions' prompt_ms, plus the host load range.
"""
import json
import statistics
import sys
from collections import defaultdict

rows = defaultdict(list)
for path in sys.argv[1:]:
    for line in open(path):
        d = json.loads(line)
        if d["ok"]:
            rows[d["label"]].append(d)


def cell(vals):
    vals = [float(v) for v in vals if v not in (None, "")]
    if not vals:
        return "-"
    lo, hi = min(vals), max(vals)
    return f"{statistics.median(vals):.0f} ({lo:.0f}-{hi:.0f}, x{hi / lo:.1f})"


print("| label | boots | host load1 | selftest prompt_ms | selftest gen_ms | q1 prompt_ms | q2 prompt_ms | q3 prompt_ms |")
print("|---|---:|---|---|---|---|---|---|")
for label, ds in rows.items():
    loads = [d["host_load1"] for d in ds]
    print(f"| {label} | {len(ds)} | {min(loads):.1f}-{max(loads):.1f} "
          f"| {cell(d['selftest']['prompt_ms'] for d in ds)} "
          f"| {cell(d['selftest']['gen_ms'] for d in ds)} "
          + " ".join(f"| {cell(d[q]['prompt_ms'] for d in ds)}" for q in ("q1", "q2", "q3")) + " |")
