#!/usr/bin/env python3
"""chat-test.py [base-url]   (default http://127.0.0.1:18080)

STREAM=0 sends the same three turns without "stream" (one JSON response per
turn) and skips the SSE checks; the recall check is the same.

Host-side check of the serving path: a three-turn conversation over
POST /v1/chat/completions with "stream": true, reading the SSE stream as it
arrives. Asserts that the model recalls a fact from turn 1 in turn 3, that
every turn ends with [DONE], and prints time to first token, tokens/s and how
many prompt tokens the KV cache let the engine skip. Standard library only.
"""
import json, os, sys, time, urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:18080"
MAX_TOKENS = int(sys.argv[2]) if len(sys.argv) > 2 else 64
STREAM = os.environ.get("STREAM", "1") != "0"


def turn_plain(messages):
    body = json.dumps({"messages": messages, "max_tokens": MAX_TOKENS, "temperature": 0}).encode()
    req = urllib.request.Request(BASE + "/v1/chat/completions", body, {"content-type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=1800) as res:
        assert res.status == 200, res.status
        j = json.loads(res.read())
    total = round(time.time() - t0, 2)
    return j["choices"][0]["message"]["content"], {"ttft_s": total, "total_s": total, "chunks": 1,
                                                   "usage": j.get("usage"), "llmos": j.get("llmos")}


def turn(messages):
    body = json.dumps({"messages": messages, "stream": True, "max_tokens": MAX_TOKENS,
                       "temperature": 0, "stream_options": {"include_usage": True}}).encode()
    req = urllib.request.Request(BASE + "/v1/chat/completions", body, {"content-type": "application/json"})
    t0 = time.time(); first = None; text = ""; stats = None; usage = None; done = False; chunks = 0
    with urllib.request.urlopen(req, timeout=1800) as res:
        assert res.status == 200, res.status
        assert res.headers["content-type"].startswith("text/event-stream"), res.headers["content-type"]
        for raw in res:                      # one line at a time, as it arrives
            line = raw.decode().rstrip("\n")
            if not line.startswith("data: "):
                continue
            data = line[6:]
            if data == "[DONE]":
                done = True
                break
            j = json.loads(data)
            assert "error" not in j, j
            usage = j.get("usage") or usage
            stats = j.get("llmos") or stats
            for c in j.get("choices", []):
                piece = c["delta"].get("content")
                if piece:
                    chunks += 1
                    first = first or time.time() - t0
                    text += piece
    assert done, "stream ended without [DONE]"
    return text, {"ttft_s": round(first or 0, 2), "total_s": round(time.time() - t0, 2), "chunks": chunks,
                  "usage": usage, "llmos": stats}


def main():
    msgs = []
    asks = ["My name is Dana and my favourite number is 7391. Please remember both.",
            "What is a unikernel? Answer in one sentence.",
            "What is my name and what is my favourite number?"]
    for i, ask in enumerate(asks, 1):
        msgs.append({"role": "user", "content": ask})
        text, m = turn(msgs) if STREAM else turn_plain(msgs)
        msgs.append({"role": "assistant", "content": text})
        s = m["llmos"]
        print(f"--- turn {i}\nuser: {ask}\nassistant: {text.strip()}")
        chunks = f"{m['chunks']} SSE content chunks" if STREAM else "no streaming"
        print(f"    ttft {m['ttft_s']} s, total {m['total_s']} s, {chunks}, "
              f"prompt {int(s['prompt_tokens'])} tok (reused {int(s['reused_tokens'])}, "
              f"{s['prompt_tokens_per_s']} tok/s), completion {int(s['completion_tokens'])} tok "
              f"({s['completion_tokens_per_s']} tok/s), usage {m['usage']}")
        if STREAM:
            assert m["chunks"] > 1, "expected a stream of several chunks"
        if i > 1:
            assert s["reused_tokens"] > 0, "KV cache was not reused across turns"
    last = msgs[-1]["content"]
    assert "Dana" in last and "7391" in last, "the model did not recall turn 1"
    print("PASS: multi-turn chat " + ("over SSE" if STREAM else "without streaming") + ", turn 1 recalled in turn 3")


if __name__ == "__main__":
    main()
