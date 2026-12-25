#!/usr/bin/env python3
"""compare.py <run.jsonl> [more.jsonl...]     The latency variants side by side.

One block of rows per configuration, one row per variant (roundtrip.py
--variants). Every time is seconds after the speaker stopped, p50 / p95.
Standard library only."""
import json, sys
from collections import defaultdict

from phrases import percentile
from report import NAMES, STAGES, pair, stage

ORDER = ["base", "short", "quiet", "both"]
LABEL = {"base": "기준(침묵 0.5초, 첫 구절 그대로)", "short": "짧은 첫 구절", "quiet": "침묵 0.3초", "both": "둘 다"}


def main():
    turns = defaultdict(list)
    for p in sys.argv[1:]:
        for line in open(p, encoding="utf-8"):
            r = json.loads(line)
            if r["type"] == "turn":
                turns[r["config"], r["asr"], r.get("variant", "base")].append(r)
    for (c, a) in dict.fromkeys((c, a) for c, a, _ in turns):
        print(f"### {NAMES[c]}, ASR {a.upper()}\n")
        head = ["", *(n for n, _, _ in STAGES), "**첫 소리**", "첫 답 소리", "답함", "말 끊김(턴)", "말 자르기(턴)", "첫 구절 글자"]
        print("| " + " | ".join(head) + " |\n|" + "---|" * len(head))
        for v in ORDER:
            t = turns.get((c, a, v))
            if not t:
                continue
            ok = [r for r in t if "error" not in r]
            gaps = [g for r in ok for g in r["gaps"] if g > 0.2]
            row = [LABEL[v], *(pair([stage(r, x, y) for r in ok]) for _, x, y in STAGES),
                   f"**{pair([r['first_audio'] for r in ok])}**", pair([r["answer_audio"] for r in ok]),
                   f"{len(ok)} / {len(t)}", f"{len(gaps)}회({sum(any(g > 0.2 for g in r['gaps']) for r in ok)}턴)",
                   sum(r["early_endpoints"] > 0 for r in t),
                   f"{percentile([len(r['spoken'][0]['text']) for r in ok], 50):.0f}"]
            print("| " + " | ".join(map(str, row)) + " |")
        print()


if __name__ == "__main__":
    main()
