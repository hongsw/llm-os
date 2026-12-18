#!/usr/bin/env python3
"""barge_report.py <run.jsonl>     tables of experiment 2 (barge.py), in Markdown."""
import collections, json, sys

from bargein import decide
from phrases import percentile

CUT = {"prefill": "프롬프트 처리 중", "first": "첫 구절", "middle": "답 중간"}
PHASE = {"prefill": "처리 중", "first": "첫 구절", "later": "그 뒤"}
KIND = {"interrupt": "끼어들기", "backchannel": "맞장구", "background": "배경 말소리"}
NAME = {"7b": "① 7B", "0.5b": "② 0.5B", "gateway": "③ 게이트웨이"}


def pp(v, f="{:.2f}"):
    v = [x for x in v if x is not None]
    if not v:
        return "-"
    return f"{f.format(percentile(v, 50))} / {f.format(percentile(v, 95))}"


def main():
    rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8")]
    meta = rows[0]
    evs = [r for r in rows if r["type"] == "event"]
    base = [r for r in rows if r["type"] == "baseline"]
    cal = [r for r in rows if r["type"] == "calibration"]
    configs = [c for c in NAME if any(e["config"] == c for e in evs)]
    print(f"측정 {meta['started']}, 커밋 {meta['commit'][:7]}, 시작 때 가용 메모리 {meta['available_mb'] / 1024:.1f} GB\n")

    print("## 정지 (멈춤 판정까지 초, 끼어든 말이 시작된 때부터)\n")
    print("| 구성 | 끊은 곳 | 끼어들기 p50 / p95 | 멈춤 | 소리가 이미 나고 있던 경우 | 그때 남아 있던 재생 버퍼 p50 |")
    print("|---|---|---|---|---|---|")
    for c in configs:
        for cut in CUT:
            e = [x for x in evs if x["config"] == c and x["cut"] == cut and x["kind"] == "interrupt"]
            st = [x for x in e if x.get("stopped")]
            snd = [x for x in st if x.get("sound_started")]
            print(f"| {NAME[c]} | {CUT[cut]} | {pp([x['stop'] for x in st])} | {len(st)} / {len(e)} | {len(snd)} |"
                  f" {pp([x['sound_left'] for x in snd], '{:.1f}').split(' / ')[0]}초 |")

    # The VAD hears the same recordings in every configuration (the machine's own voice is not mixed in),
    # so its verdicts are counted once, from the first configuration.
    one = [x for x in evs if x["config"] == configs[0]]
    print(f"\n## 놓친 끼어들기와 잘못된 멈춤 (VAD가 들은 기록으로 규칙별 계산, {NAME[configs[0]]}의 사건)\n")
    rules = [(f"말소리 {s}초", s, -1e9) for s in (0.2, 0.3, 0.5, 0.8)] + \
            [(f"말소리 {s}초 + 사용자보다 10 dB 넘게 작은 소리 무시", s, meta["user_db"] - 10) for s in (0.3, 0.5)]
    print("| 규칙 | 정지 p50 / p95 | 놓친 끼어들기 | 잘못된 멈춤: 맞장구 | 잘못된 멈춤: 배경 말소리 |")
    print("|---|---|---|---|---|")
    for name, s, db in rules:
        out = collections.defaultdict(list)
        for x in one:
            t = decide(x["trace"], s, db)
            out[x["kind"]].append(t)
        it = [t for t, x in zip(out["interrupt"], [x for x in one if x["kind"] == "interrupt"])
              if t is not None and t <= x["speech_seconds"] + meta["miss"]]
        n = len(out["interrupt"])
        miss = n - len(it)
        fb = sum(t is not None for t in out["backchannel"])
        fg = sum(t is not None for t in out["background"])
        live = " (측정에 쓴 규칙)" if s == meta["min_speech"] and db < -1e8 else ""
        print(f"| {name}{live} | {pp(it)} | {miss} / {n} ({100 * miss / n:.0f}%) | {fb} / {len(out['backchannel'])} "
              f"({100 * fb / len(out['backchannel']):.0f}%) | {fg} / {len(out['background'])} ({100 * fg / len(out['background']):.0f}%) |")

    print("\n## 다음 턴의 첫 토큰 (초, 연결을 닫은 직후 보낸 요청부터)\n")
    print("| 구성 | 프롬프트 | 끊은 곳 | 실제로 끊긴 곳 | 다음 턴 p50 / p95 | 평소 p50 | **늦어진 정도 p50 / p95** | 생성이 실제로 끝난 때(닫은 뒤) p50 / 최대 | 재사용 / 새로 처리한 토큰 p50 |")
    print("|---|---|---|---|---|---|---|---|---|")
    worst = {}
    for c in configs:
        for tokens in (64, 512, 2048):
            b = [x["next_ttft"] for x in base if x["config"] == c and x["tokens"] == tokens and x.get("next_ttft")]
            usual = percentile(b, 50) if b else None
            for cut in CUT:
                e = [x for x in evs if x["config"] == c and x["tokens"] == tokens and x["cut"] == cut
                     and x["kind"] == "interrupt" and (x.get("next") or {}).get("ttft")]
                if not e:
                    continue
                ph = collections.Counter(PHASE[x["phase"]] for x in e)
                t2 = [x["next"]["ttft"] for x in e]
                late = [t - usual for t in t2] if usual is not None else []
                srv = [x["server"]["ended_after_close"] for x in e if (x.get("server") or {}).get("ended_after_close") is not None]
                st = [x["next"]["stats"] for x in e if x["next"].get("stats")]
                reuse = (f"{percentile([s['reused_tokens'] for s in st], 50):.0f} / "
                         f"{percentile([s['prompt_tokens'] - s['reused_tokens'] for s in st], 50):.0f}") if st else "알 수 없음"
                worst[c] = max(worst.get(c, -9), percentile(late, 50) if late else -9)
                print(f"| {NAME[c]} | {tokens} | {CUT[cut]} | {', '.join(f'{k} {v}' for k, v in ph.items())} | {pp(t2)} |"
                      f" {usual:.2f} | **{pp(late)}** | {pp(srv).split(' / ')[0] + ' / ' + (f'{max(srv):.2f}' if srv else '-')} | {reuse} |")

    print("\n## 평소의 다음 턴 (끊지 않고 답을 다 받은 뒤 같은 다음 질문)\n")
    print("| 구성 | 프롬프트(실제 토큰) | 첫 턴의 첫 토큰 p50 | 다음 턴의 첫 토큰 p50 / p95 | 재사용 / 새로 처리한 토큰 p50 | n |")
    print("|---|---|---|---|---|---|")
    for c in configs:
        for tokens in (64, 512, 2048):
            b = [x for x in base if x["config"] == c and x["tokens"] == tokens and x.get("next_ttft")]
            st = [x["next_stats"] for x in b if x.get("next_stats")]
            real = [x["first_stats"]["prompt_tokens"] for x in b if x.get("first_stats")]
            reuse = (f"{percentile([s['reused_tokens'] for s in st], 50):.0f} / "
                     f"{percentile([s['prompt_tokens'] - s['reused_tokens'] for s in st], 50):.0f}") if st else "알 수 없음"
            print(f"| {NAME[c]} | {tokens} ({percentile(real, 50):.0f}) | {pp([x['first_ttft'] for x in b]).split(' / ')[0]} |"
                  f" {pp([x['next_ttft'] for x in b])} | {reuse} | {len(b)} |" if real else
                  f"| {NAME[c]} | {tokens} | {pp([x['first_ttft'] for x in b]).split(' / ')[0]} | {pp([x['next_ttft'] for x in b])} | {reuse} | {len(b)} |")

    print("\n## 판정에 쓰는 값\n")
    for c in configs:
        print(f"- {NAME[c]}: 칸별 '늦어진 정도' p50의 최댓값 {worst.get(c, float('nan')):.2f}초")
    errs = [x for x in evs if x.get("error") or (x.get("next") or {}).get("error")]
    print(f"- 오류가 난 사건 {len(errs)}개 / 전체 {len(evs)}개. 보정: " +
          "; ".join(f"{NAME[x['config']]} 블록 {x['block']} 고정 부분 {x['overhead_tokens']:.0f}토큰, 토큰당 {x['chars_per_token']:.2f}자" for x in cal))


if __name__ == "__main__":
    main()
