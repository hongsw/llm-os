#!/usr/bin/env python3
"""report.py <run.jsonl> [more.jsonl...] [--variant NAME]     Markdown tables for a round-trip run.

Every time is seconds after the speaker stopped, p50 / p95. Turns without an
answer are counted, not averaged. Standard library only."""
import csv, json, re, sys
from collections import defaultdict
from pathlib import Path

from phrases import percentile

STAGES = [("턴 판정", None, "endpoint"), ("ASR", "endpoint", "asr_done"), ("첫 토큰", "asr_done", "first_token"),
          ("첫 구절", "first_token", "first_phrase"), ("TTS", "first_phrase", "first_audio")]
MARKS = [("턴 판정", "endpoint"), ("ASR 끝", "asr_done"), ("첫 토큰", "first_token"), ("첫 구절", "first_phrase"),
         ("**첫 소리**", "first_audio"), ("첫 답 소리", "answer_audio")]
NAMES = {"7b": "① 7B", "0.5b": "② 0.5B", "gateway": "③ 게이트웨이",
         "0.5b-2cpu": "② 0.5B 2 vCPU 2스레드", "0.5b-2cpu-1t": "② 0.5B 2 vCPU 1스레드"}


def pair(values, digits=2):
    v = [x for x in values if x is not None]
    return f"{percentile(v, 50):.{digits}f} / {percentile(v, 95):.{digits}f}" if v else "-"


def stage(r, a, b):
    return r[b] - (r[a] if a else 0)


def edits(a, b):
    row = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        prev, row[0] = row[0], i
        for j, y in enumerate(b, 1):
            prev, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, prev + (x != y))
    return row[-1]


def letters(s):
    return re.sub(r"[\W_]", "", s)


def table(head, rows):
    print("| " + " | ".join(head) + " |\n|" + "---|" * len(head))
    for r in rows:
        print("| " + " | ".join(map(str, r)) + " |")
    print()


def main():
    args, variant = sys.argv[1:], None
    if "--variant" in args:
        i = args.index("--variant")
        variant, args = args[i + 1], args[:i] + args[i + 2:]
    rows = [json.loads(l) for p in args for l in open(p, encoding="utf-8")]
    turns = defaultdict(list)
    for r in rows:
        if r["type"] == "turn" and variant in (None, r.get("variant", "base")):
            turns[r["config"], r["asr"]].append(r)
    keys = [(c, a) for c in NAMES for a in ("cpu", "gpu") if (c, a) in turns]
    ok = {k: [r for r in turns[k] if "error" not in r] for k in keys}
    head = ["", *(f"{NAMES[c]}, ASR {a.upper()}" for c, a in keys)]

    print("### 말이 끝난 뒤 각 시각 (초, p50 / p95)\n")
    table(head, [[n, *(pair([r[f] for r in ok[k]]) for k in keys)] for n, f in MARKS])
    print("### 단계별 길이 (초, p50 / p95)\n")
    table(head, [[n, *(pair([stage(r, a, b) for r in ok[k]], 3) for k in keys)] for n, a, b in STAGES])
    print("### 첫 소리에서 첫 구절 단계가 차지하는 몫\n")
    table(head, [["(첫 토큰~첫 구절) ÷ 첫 소리, 중앙값",
                  *(f"{100 * percentile([stage(r, 'first_token', 'first_phrase') / r['first_audio'] for r in ok[k]], 50):.0f}%" for k in keys)],
                 ["(ASR 끝~첫 구절) ÷ 첫 소리, 중앙값",
                  *(f"{100 * percentile([stage(r, 'asr_done', 'first_phrase') / r['first_audio'] for r in ok[k]], 50):.0f}%" for k in keys)]])

    def speed(r):
        n = (r.get("usage") or {}).get("completion_tokens") or r["chunks"]
        d = r["last_token"] - r["first_token"]
        return (n - 1) / d if n > 5 and d > 0 else None

    print("### 말 끊김과 그 밖\n")
    table(head, [
        ["시도 / 답함", *(f"{len(turns[k])} / {len(ok[k])}" for k in keys)],
        ["답한 턴 중 0.2초 넘는 빈 구간(횟수)", *(sum(g > 0.2 for r in ok[k] for g in r["gaps"]) for k in keys)],
        ["0.2초 이하 빈 구간(횟수)", *(sum(g <= 0.2 for r in ok[k] for g in r["gaps"]) for k in keys)],
        ["재생 구절이 2개 이상인 턴", *(sum(len(r["spoken"]) > 1 for r in ok[k]) for k in keys)],
        ["말 자르기(턴)", *(sum(r["early_endpoints"] > 0 for r in turns[k]) for k in keys)],
        ["생성 속도(tok/s, 중앙값)", *(f"{percentile([s for r in ok[k] if (s := speed(r))], 50):.0f}" for k in keys)],
        ["생성 속도(서버가 잰 값, tok/s, 중앙값)", *(f"{percentile([r['llmos']['completion_tokens_per_s'] for r in ok[k] if r.get('llmos')], 50):.0f}"
                                          if any(r.get("llmos") for r in ok[k]) else "-" for k in keys)],
        ["첫 구절 글자 수(중앙값)", *(f"{percentile([len(r['spoken'][0]['text']) for r in ok[k]], 50):.0f}" for k in keys)],
        ["답 길이(재생 초, 중앙값)", *(f"{percentile([sum(s['seconds'] for s in r['spoken']) for r in ok[k]], 50):.1f}" for k in keys)],
        ["토큰 한도에 걸린 답", *(sum((r.get("usage") or {}).get("completion_tokens", 0) >= 96 for r in ok[k]) for k in keys)],
        ["TTS가 못 읽는 글자가 있던 턴", *(sum(r["unreadable"] > 0 for r in ok[k]) for k in keys)],
        ["호스트 load 1분(중앙값, 최대)", *(f"{percentile([r['load1'] for r in turns[k]], 50):.1f}, {max(r['load1'] for r in turns[k]):.1f}" for k in keys)],
        ["게스트 페이지 재읽기(합)", *(sum(r["guest_refaults"] for r in turns[k]) for k in keys)]])

    with open(Path(__file__).parent / "clips.tsv", encoding="utf-8") as f:
        truth = {r["clip"]: r["sentence"] for r in csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE)}
    print("### ASR 글자 오류율 (구두점·띄어쓰기 제외)\n")
    res = []
    for a in ("cpu", "gpu"):
        heard = {r["clip"]: r.get("heard", "") for k in keys if k[1] == a for r in turns[k]}
        if not heard:
            continue
        e = {c: edits(letters(truth[c]), letters(h)) for c, h in heard.items()}
        n = sum(len(letters(truth[c])) for c in heard)
        res.append([a.upper(), f"{100 * sum(e.values()) / n:.1f}%", f"{sum(v == 0 for v in e.values())} / {len(e)}"])
    table(["ASR", "CER", "완전히 맞은 문장"], res)

    print("### 반복(블록)마다 첫 소리 p50\n")
    blocks = sorted({r["block"] for k in keys for r in ok[k]})
    table(["블록", *head[1:]], [[b, *(f"{percentile([r['first_audio'] for r in ok[k] if r['block'] == b], 50):.2f}" for k in keys)] for b in blocks])

    print("### 폭포 (단계 길이의 중앙값, 한 칸 25 ms)\n\n```text")
    for c, a in keys:
        print(f"{NAMES[c]}, ASR {a.upper()}")
        at = 0.0
        for n, x, y in STAGES:
            d = percentile([stage(r, x, y) for r in ok[c, a]], 50)
            pad = " " * (9 - sum(2 if ord(ch) > 0x2E80 else 1 for ch in n))
            print(f"  {n}{pad}{' ' * round(at / .025)}{'█' * max(1, round(d / .025))} {1000 * d:.0f} ms")
            at += d
        print()
    print("```\n\n### 답하지 못한 턴\n")
    for k in keys:
        for r in turns[k]:
            if "error" in r:
                print(f"- {NAMES[k[0]]}, ASR {k[1].upper()}, {r['clip']}: {r['error']}")


if __name__ == "__main__":
    main()
