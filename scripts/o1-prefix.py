#!/usr/bin/env python3
"""o1-prefix.py <base-url> [--model NAME] [--metrics URL] [--rounds 5] [--json FILE]

O1 first experiment (docs/LAYERS.md 5.2): one assistant turn is four model
calls, analysis -> tool -> answer -> follow-ups. Two prompt layouts are run
alternately, `--rounds` times each:

  split   (1) every stage has its own system prompt (role line first, then
              the rules; the tool table only in the tool stage), then the
              conversation, then the stage input
  shared  (2) every stage uses the same prefix: rules, tool table,
              conversation; the stage instruction and its input come last

Per stage it records prompt tokens, reused (cached) prompt tokens, the
recomputed remainder, completion tokens and the client's time to first token.

Where the cached count comes from:
  * builtin engine (A): the `llmos.reused_tokens` the guest already returns.
  * gateway (B): the gateway has no `llmos` stats, so with --metrics the
    upstream vLLM's Prometheus counters vllm:prefix_cache_hits_total and
    vllm:prefix_cache_queries_total are read before and after every request.
    The upstream is shared: a request whose queries delta differs from its
    prompt_tokens had company and is flagged `noisy`.

The test sentences are made up and public. Every run starts the system
prompt with a random run id so that an earlier run cannot warm the upstream
cache; within a run, cross-round reuse of the static rules is real and kept.
Standard library only.
"""
import argparse, json, random, re, statistics, sys, time, urllib.request

RULES = """당신은 개인 비서 에이전트다. 다음 규칙을 지킨다.
1. 사용자가 요청한 일만 한다. 요청에 없는 일정이나 메모를 만들지 않는다.
2. 날짜와 시각은 Asia/Seoul 기준이며, 상대 날짜(내일, 다음 주)는 오늘 2026-12-18(금)을 기준으로 바꾼다.
3. 다른 사람에게 보내는 메시지는 보내기 전에 반드시 사용자에게 확인받는다.
4. 도구를 부를 때는 도구 표에 있는 이름과 인자만 쓴다. 표에 없는 도구를 지어내지 않는다.
5. 도구 결과에 없는 사실을 답에 넣지 않는다. 모르면 모른다고 한다.
6. 답은 한국어로, 세 문장 이내로 한다. 목록이 필요하면 다섯 줄 이내로 한다.
7. 개인정보(전화번호, 주소, 계좌)는 답에 그대로 옮기지 않는다.
8. 같은 요청이 반복되면 이전 결과를 다시 쓰고 도구를 또 부르지 않는다.
9. 시간이 겹치는 일정이 있으면 만들기 전에 알린다.
10. 확신이 없으면 추측하지 말고 짧게 되묻는다."""

TOOLS = """도구 표:
- calendar.search(from: 날짜, to: 날짜, query?: 문자열) -> 일정 목록
- calendar.create(title: 문자열, start: 시각, end: 시각, attendees?: 이름 목록) -> 일정 id
- calendar.move(id: 일정 id, start: 시각, end: 시각) -> 성공 여부
- notes.search(query: 문자열, limit?: 정수) -> 메모 목록
- notes.append(id: 메모 id, text: 문자열) -> 성공 여부
- contacts.lookup(name: 문자열) -> 연락처 id
- message.draft(to: 연락처 id, text: 문자열) -> 초안 id (보내지 않음)
- weather.forecast(city: 문자열, date: 날짜) -> 날씨 요약"""

HISTORY = [
    {"role": "user", "content": "이번 주 금요일 일정 좀 알려 줘."},
    {"role": "assistant", "content": "오늘(12월 18일 금) 일정은 10시 주간 회의, 14시 디자인 리뷰 두 개입니다."},
    {"role": "user", "content": "디자인 리뷰는 누구랑 하는 거였지?"},
    {"role": "assistant", "content": "디자인 리뷰 참석자는 김하늘, 박서준 두 분입니다."},
]

# (request, simulated tool result). Public, made-up sentences.
REQUESTS = [
    ("다음 주 화요일 오후 3시에 김하늘이랑 한 시간짜리 기획 회의 잡아 줘.",
     '{"calendar.search": [{"id": "ev-311", "title": "치과", "start": "2026-12-22T15:30", "end": "2026-12-22T16:00"}]}'),
    ("지난번 '분기 회고' 메모에 이번 회의에서 나온 할 일 세 가지를 덧붙여 줘: 일정표 공유, 예산 재검토, 다음 회고 날짜 정하기.",
     '{"notes.search": [{"id": "nt-42", "title": "분기 회고", "updated": "2026-12-11"}]}'),
    ("내일 부산 날씨 어때? 비 오면 오후 산책 일정을 실내로 바꿔야 해.",
     '{"weather.forecast": {"city": "부산", "date": "2026-12-19", "summary": "오후 비, 최고 9도"}}'),
    ("박서준에게 디자인 리뷰 자료를 월요일까지 보내 달라는 메시지 초안 써 줘.",
     '{"contacts.lookup": {"id": "ct-7", "name": "박서준"}}'),
    ("오늘 14시 디자인 리뷰를 16시로 옮겨 줘. 다른 일정이랑 겹치는지도 봐 줘.",
     '{"calendar.search": [{"id": "ev-208", "title": "디자인 리뷰", "start": "2026-12-18T14:00", "end": "2026-12-18T15:00"}, {"id": "ev-209", "title": "1:1", "start": "2026-12-18T16:30", "end": "2026-12-18T17:00"}]}'),
]

# Stage instructions (identical text in both layouts) and output caps.
STAGES = [
    ("analysis", 96, "의도를 분석하라. JSON 한 줄로만 답하라: {\"intent\": 문자열, \"slots\": 객체, \"needs_tool\": 참/거짓}"),
    ("tool", 96, "도구 표에서 부를 도구 하나를 고르라. JSON 한 줄로만 답하라: {\"tool\": 이름, \"args\": 객체}"),
    ("answer", 160, "도구 결과를 바탕으로 사용자에게 답하라. 규칙 6을 지킨다."),
    ("followup", 64, "사용자가 다음에 물을 만한 짧은 후속 질문 세 개를 한 줄에 하나씩 제안하라."),
]

# Layout (1): role line per stage, first in the system prompt.
SPLIT_ROLE = {
    "analysis": "당신은 사용자 요청의 의도를 분석하는 분석기다.",
    "tool": "당신은 요청을 처리할 도구를 고르는 도구 선택기다.",
    "answer": "당신은 도구 결과를 사용자에게 설명하는 응답기다.",
    "followup": "당신은 사용자가 이어서 물을 질문을 제안하는 도우미다.",
}


def stage_input(name, req, tool_result, outs):
    """The per-stage material: earlier stage outputs and the tool result."""
    parts = [f"[요청] {req}"]
    if name in ("tool", "answer", "followup"):
        parts.append(f"[분석] {outs['analysis']}")
    if name in ("answer", "followup"):
        parts.append(f"[도구 호출] {outs['tool']}\n[도구 결과] {tool_result}")
    if name == "followup":
        parts.append(f"[보낸 답] {outs['answer']}")
    return "\n".join(parts)


def build(layout, run_id, name, instr, req, tool_result, outs):
    body = stage_input(name, req, tool_result, outs) + f"\n\n[단계: {name}] {instr}"
    if layout == "shared":
        system = f"run {run_id}\n{RULES}\n\n{TOOLS}"
        return [{"role": "system", "content": system}] + HISTORY + [{"role": "user", "content": body}]
    system = f"{SPLIT_ROLE[name]}\nrun {run_id}\n" + ("" if name == "followup" else RULES)
    if name == "tool":
        system += "\n\n" + TOOLS
    return [{"role": "system", "content": system}] + HISTORY + [{"role": "user", "content": body}]


def metrics(url):
    """(hits, queries) summed over the upstream's prefix-cache counters."""
    text = urllib.request.urlopen(url, timeout=10).read().decode()
    def total(name):
        return sum(float(m.group(1)) for m in re.finditer(rf"^{name}(?:{{[^}}]*}})? ([0-9.e+]+)$", text, re.M))
    return total("vllm:prefix_cache_hits_total"), total("vllm:prefix_cache_queries_total")


def call(args, messages, max_tokens):
    body = {"messages": messages, "stream": True, "max_tokens": max_tokens, "temperature": 0, "seed": 7,
            "stream_options": {"include_usage": True}}
    if args.model:
        body["model"] = args.model
    if args.no_think:
        body["chat_template_kwargs"] = {"enable_thinking": False}
    req = urllib.request.Request(args.base + "/v1/chat/completions", json.dumps(body).encode(),
                                 {"content-type": "application/json"})
    before = metrics(args.metrics) if args.metrics else None
    t0 = time.time(); first = None; text = ""; usage = None; stats = None; done = False
    with urllib.request.urlopen(req, timeout=1800) as res:
        for raw in res:
            line = raw.decode().strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                done = True
                break
            j = json.loads(data)
            if "error" in j:
                raise RuntimeError(j)
            usage = j.get("usage") or usage
            stats = j.get("llmos") or stats
            for c in j.get("choices", []):
                piece = (c.get("delta") or {}).get("content")
                if piece:
                    first = first or time.time() - t0
                    text += piece
    total = time.time() - t0
    if not done:
        raise RuntimeError("stream ended without [DONE]")
    r = {"ttft_s": round(first if first is not None else total, 3), "total_s": round(total, 3),
         "prompt_tokens": usage["prompt_tokens"], "completion_tokens": usage["completion_tokens"]}
    if stats:  # builtin engine
        r["reused_tokens"] = int(stats["reused_tokens"])
        r["prompt_ms"] = round(stats["prompt_ms"], 1)
        r["gen_ms"] = round(stats["gen_ms"], 1)
    elif before:
        time.sleep(0.3)  # counters are updated when the request finishes
        after = metrics(args.metrics)
        hits, queries = after[0] - before[0], after[1] - before[1]
        r["reused_tokens"] = int(hits)
        r["queries_delta"] = int(queries)
        r["noisy"] = int(queries) != usage["prompt_tokens"]
    else:
        details = usage.get("prompt_tokens_details") or {}
        if "cached_tokens" in details:
            r["reused_tokens"] = int(details["cached_tokens"] or 0)
    if "reused_tokens" in r:
        r["recomputed_tokens"] = r["prompt_tokens"] - r["reused_tokens"]
    return text.strip(), r


def turn(args, layout, run_id, idx):
    req, tool_result = REQUESTS[idx % len(REQUESTS)]
    outs, rows = {}, []
    for name, cap, instr in STAGES:
        text, r = call(args, build(layout, run_id, name, instr, req, tool_result, outs), cap)
        outs[name] = text.replace("\n", " ")[:400]
        r.update(layout=layout, round=idx + 1, stage=name, text=outs[name][:120])
        rows.append(r)
        print(json.dumps(r, ensure_ascii=False), flush=True)
    return rows


def summarize(rows):
    def med(xs):
        return round(statistics.median(xs), 3) if xs else None
    print("\nper stage, median over rounds")
    print("layout  stage     prompt  reused  recomp  compl   ttft_s  prompt_ms  gen_ms")
    for layout in ("split", "shared"):
        for name, _, _ in STAGES:
            rs = [r for r in rows if r["layout"] == layout and r["stage"] == name]
            g = lambda k: med([r[k] for r in rs if k in r])
            print(f"{layout:7} {name:9} {g('prompt_tokens')!s:>6} {g('reused_tokens')!s:>7} "
                  f"{g('recomputed_tokens')!s:>7} {g('completion_tokens')!s:>6} {g('ttft_s')!s:>8} "
                  f"{g('prompt_ms')!s:>10} {g('gen_ms')!s:>7}")
    print("\nper turn (sum of 4 stages), median over rounds")
    for layout in ("split", "shared"):
        per = {}
        for r in rows:
            if r["layout"] == layout:
                t = per.setdefault(r["round"], {})
                for k in ("prompt_tokens", "reused_tokens", "recomputed_tokens", "completion_tokens",
                          "ttft_s", "total_s", "prompt_ms", "gen_ms"):
                    if k in r:
                        t[k] = t.get(k, 0) + r[k]
        keys = sorted({k for t in per.values() for k in t})
        print(layout, {k: med([t[k] for t in per.values() if k in t]) for k in keys})
    noisy = [r for r in rows if r.get("noisy")]
    if noisy:
        print(f"\n{len(noisy)} request(s) had upstream company (queries delta != prompt_tokens)")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("base")
    p.add_argument("--model")
    p.add_argument("--metrics", help="upstream Prometheus URL, e.g. http://127.0.0.1:8282/metrics")
    p.add_argument("--rounds", type=int, default=5)
    p.add_argument("--no-think", action="store_true", help="send chat_template_kwargs enable_thinking=false")
    p.add_argument("--json")
    args = p.parse_args()
    run_id = "%08x" % random.getrandbits(32)
    rows = []
    for i in range(args.rounds):
        for layout in (("split", "shared") if i % 2 == 0 else ("shared", "split")):
            rows += turn(args, layout, run_id, i)
    summarize(rows)
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"run_id": run_id, "rows": rows}, f, ensure_ascii=False, indent=1)


if __name__ == "__main__":
    sys.exit(main())
