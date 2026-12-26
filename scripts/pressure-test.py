#!/usr/bin/env python3
"""pressure-test.py [base-url] [turns] [max-tokens]   (default http://127.0.0.1:18080 40 200)

Long-conversation load for the memory pressure contract (llmos-pressure v1,
docs/memory-pressure.ko.md 10절). One conversation grows turn by turn (the
client resends the whole history, as OpenAI clients do) until it is far past
the engine's context. After every turn it records the HTTP status, the error
type, prompt/reused/completion tokens, latency, and whether the machine still
answers /healthz (a dead beam.smp or VM refuses the connection).

It stops after 3 failed turns in a row, or when /healthz stops answering.
At the end it reads /v1/llmos/audit and counts the kv_compressed entries,
and prints one JSON summary line (prefix SUMMARY). Standard library only.

CRITICAL=1 instead sends one new conversation and one continuation and
prints their statuses (for a run where the thresholds put the Manager at
critical: a new session must get 503 memory_pressure, the continuation not).
"""
import hashlib, json, os, sys, time, urllib.error, urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:18080"
TURNS = int(sys.argv[2]) if len(sys.argv) > 2 else 40
MAX_TOKENS = int(sys.argv[3]) if len(sys.argv) > 3 else 200

TOPICS = ["the history of lighthouses", "how bread rises", "the water cycle", "why the sky is blue",
          "how bees make honey", "the first railways", "how a violin makes sound", "coral reefs",
          "the printing press", "how glaciers move", "paper making", "the moon's phases"]


def post(messages):
    body = json.dumps({"messages": messages, "max_tokens": MAX_TOKENS, "temperature": 0}).encode()
    req = urllib.request.Request(BASE + "/v1/chat/completions", body, {"content-type": "application/json"})
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=1800) as res:
            return res.status, json.loads(res.read()), round(time.time() - t0, 2), dict(res.headers)
    except urllib.error.HTTPError as e:
        try:
            j = json.loads(e.read())
        except Exception:
            j = {}
        return e.code, j, round(time.time() - t0, 2), dict(e.headers)
    except Exception as e:  # connection refused/reset: the machine is gone
        return None, {"error": {"type": "connection", "message": repr(e)}}, round(time.time() - t0, 2), {}


def alive():
    try:
        with urllib.request.urlopen(BASE + "/healthz", timeout=10) as res:
            return res.status == 200
    except Exception:
        return False


def get(path):
    try:
        with urllib.request.urlopen(BASE + path, timeout=30) as res:
            return json.loads(res.read())
    except Exception as e:
        return {"error": repr(e)}


def critical():
    s1, j1, _, h1 = post([{"role": "user", "content": "hello"}])
    s2, j2, _, _ = post([{"role": "user", "content": "hello"}, {"role": "assistant", "content": "Hi."},
                         {"role": "user", "content": "how are you?"}])
    print("SUMMARY " + json.dumps({"new_session": {"status": s1, "error": j1.get("error"),
                                                   "retry_after": h1.get("retry-after") or h1.get("Retry-After")},
                                   "continuation": {"status": s2, "error": j2.get("error")}}))


def main():
    messages = [{"role": "system", "content": "You are a helpful assistant. Answer in about 150 words."}]
    rows, fails, t_start = [], 0, time.time()
    for n in range(1, TURNS + 1):
        word = "code%03d" % (n * 7)
        messages.append({"role": "user", "content": "Turn %d. The code word for this turn is %s. "
                         "Write a detailed paragraph about %s." % (n, word, TOPICS[n % len(TOPICS)])})
        status, j, secs, _ = post(messages)
        llmos = j.get("llmos") or {}
        row = {"turn": n, "status": status, "s": secs,
               "error": (j.get("error") or {}).get("type"),
               "message": ((j.get("error") or {}).get("message") or "")[:120],
               "prompt_tokens": llmos.get("prompt_tokens"), "reused": llmos.get("reused_tokens"),
               "completion": llmos.get("completion_tokens"), "shifted": llmos.get("shifted_tokens"),
               "prompt_s": round((llmos.get("prompt_ms") or 0) / 1000, 2), "alive": None}
        if status == 200:
            fails = 0
            text = j["choices"][0]["message"]["content"]
            row["sha"] = hashlib.sha256(text.encode()).hexdigest()[:12]
            row["id"] = j.get("id")
            row["head"] = text[:80]
            messages.append({"role": "assistant", "content": text})
        else:
            fails += 1
            messages.pop()
        row["alive"] = alive()
        rows.append(row)
        print("TURN " + json.dumps(row), flush=True)
        if not row["alive"] or fails >= 3:
            break
    # Recall probe: one question per turn, each against the same history
    # (nothing appended). The code words of the last turns are still in the
    # context after compression; the first turn's is not.
    recall, ids = None, []
    if os.environ.get("RECALL", "1") == "1" and rows and rows[-1]["status"] == 200:
        n = rows[-1]["turn"]
        recall = {"hits": {}, "answers": {}, "shifted": {}, "s": {}}
        for t in [n, n - 1, n - 2, 1]:
            q = "What was the code word for turn %d? Reply with the code word only." % t
            status, j, secs, _ = post(messages + [{"role": "user", "content": q}])
            text = j["choices"][0]["message"]["content"] if status == 200 else ""
            recall["hits"][str(t)] = ("code%03d" % (t * 7)) in text
            recall["answers"][str(t)] = text[:60]
            recall["shifted"][str(t)] = (j.get("llmos") or {}).get("shifted_tokens")
            recall["s"][str(t)] = secs
            ids.append(j.get("id"))
        print("RECALL " + json.dumps(recall), flush=True)
    audit = get("/v1/llmos/audit")
    entries = audit.get("data", []) if isinstance(audit, dict) else []
    kv = [e for e in entries if e.get("change") == "kv_compressed"]
    answer_ids = {r.get("id") for r in rows} | set(ids)
    ok = [r for r in rows if r["status"] == 200]
    summary = {
        "turns_sent": len(rows), "turns_ok": len(ok),
        "first_failure": next((r for r in rows if r["status"] != 200), None),
        "alive_at_end": alive(), "max_prompt_tokens": max([r["prompt_tokens"] or 0 for r in ok] or [0]),
        "kv_compressed_entries": len(kv), "tokens_dropped_total": sum(e["kv"]["tokens_dropped"] for e in kv),
        "kv_compressed_last": kv[-1] if kv else None, "wall_s": round(time.time() - t_start, 1),
        # every kv_compressed entry names the id of an answer this client got
        "kv_compressed_turn_ids_match": len(kv) > 0 and all(e["kv"]["turn_id"] in answer_ids for e in kv),
        "recall": recall,
    }
    print("SUMMARY " + json.dumps(summary), flush=True)


if __name__ == "__main__":
    critical() if os.environ.get("CRITICAL") == "1" else main()
