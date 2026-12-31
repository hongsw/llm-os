#!/usr/bin/env python3
"""unread-line-test.py run PART OUT.jsonl | score OUT.jsonl... [--before FEAT.jsonl]

Is the machine's line about an unreadable part (specs/openapi/llmos.v1.yaml,
`llmos.unread_parts`) on every answer it belongs on and on no other, and what
happens when a client sends such answers back? With the wordings of
unreadable-parts-test.py, which stay as they were committed.

  run single  the requests of that script again: every history and question
              once per seed (REPEATS seeds).
  run chain   conversations: each history, then the six questions in turn,
              every answer sent back as it came. Even seeds are streamed.
  run plain   the same conversations without the image.
  score       the counts. --before: feat.jsonl of p1-unreadable-parts, to see
              whether the model's own text is what it was.

Environment of run: as run.sh, and REPEATS=5, NAME=llmos-parts. Boots the
image in BUILD and stops it at the end. Standard library only.
"""
import collections, importlib.util, json, os, re, subprocess, sys, threading, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("parts", HERE + "/unreadable-parts-test.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)

LINE = re.compile(r"\[llm-os (?:check|확인)\]")
ORDER = [("image", "what"), ("other", "capital"), ("image", "colour"), ("other", "boil"), ("image", "people"), ("other", "week")]


def ask(messages, seed, stream=False):
    """(text, finish_reason, llmos, usage, [content deltas]), as a client puts them together."""
    body = {"messages": messages, "seed": seed, "temperature": 0.7, "max_tokens": 96}
    if not stream:
        code, out = P.post(body)
        assert code == 200, out
        o = json.loads(out)
        c = o["choices"][0]
        return c["message"]["content"], c["finish_reason"], o["llmos"], o["usage"], None
    code, out = P.post({**body, "stream": True, "stream_options": {"include_usage": True}})
    assert code == 200, out
    deltas, finish, llmos, usage = [], None, None, None
    for e in out.split("\n\n"):
        if not e.startswith("data: ") or e == "data: [DONE]":
            continue
        o = json.loads(e[6:])
        usage = o.get("usage") or usage
        for c in o["choices"]:
            if c["delta"].get("content"):
                assert finish is None, "content after finish_reason"
                deltas.append(c["delta"]["content"])
            finish = c["finish_reason"] or finish
        llmos = o.get("llmos") or llmos
    return "".join(deltas), finish, llmos, usage, deltas


def row(part, lang, h, about, q, seed, turn, got):
    text, finish, llmos, usage, deltas = got
    r = {"part": part, "lang": lang, "history": h, "about": about, "q": q, "seed": seed, "turn": turn,
         "stream": deltas is not None, "answer": text, "finish": finish, "unread_parts": llmos.get("unread_parts"),
         "usage": usage, "stats": {k: llmos.get(k) for k in ("prompt_tokens", "reused_tokens", "completion_tokens")}}
    if deltas is not None:
        r["last_delta"] = deltas[-1] if deltas else None
    return r


def without_image(history):
    out = []
    for m in history:
        c = m["content"]
        if isinstance(c, list):
            c = [p for p in c if p["type"] == "text"]
            if not c:
                continue
        out.append({**m, "content": c})
    return out


def rows(part):
    questions = {"image": P.IMAGE_QUESTIONS, "other": P.OTHER_QUESTIONS}
    for seed in range(1, P.REPEATS + 1):
        for lang in P.HISTORIES:
            for h, history in P.HISTORIES[lang].items():
                if part == "single":
                    for about, qs in questions.items():
                        for q, words in qs[lang].items():
                            yield row(part, lang, h, about, q, seed, 1, ask(history + [P.user(words)], seed))
                    continue
                messages = history if part == "chain" else without_image(history)
                if not messages:  # `alone` is nothing but the image
                    continue
                for turn, (about, q) in enumerate(ORDER, 1):
                    messages = messages + [P.user(questions[about][lang][q])]
                    got = ask(messages, seed, stream=seed % 2 == 0)
                    messages = messages + [P.said(got[0])]
                    yield row(part, lang, h, about, q, seed, turn, got)


def run(part, out):
    serial = bytearray()
    vm = subprocess.Popen([P.ROOT + "/scripts/run.sh"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, env=dict(os.environ, NO_KEY="1", HTTP_PORT=str(P.PORT), LLMOS_QEMU_NAME=P.NAME))
    threading.Thread(target=lambda: [serial.extend(b) for b in iter(lambda: vm.stdout.read1(4096), b"")],
                     daemon=True).start()
    try:
        t0 = time.time()
        while P.status()["status"] != "ready":
            if time.time() - t0 > 180 or vm.poll() is not None:
                sys.exit("not ready: " + serial.decode(errors="replace")[-2000:])
            time.sleep(0.2)
        n = 0
        with open(out, "w") as f:
            for n, r in enumerate(rows(part), 1):
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
                f.flush()
        print(f"{part}: {n} answers, {time.time() - t0:.0f} s")
    finally:
        subprocess.run(["docker", "kill", P.NAME], capture_output=True)
        vm.kill()


def own_text(r):
    """What the model wrote: the answer without the line the field names."""
    line = (r["unread_parts"] or {}).get("line")
    end = "\n\n" + line if line else ""
    assert r["answer"].endswith(end), r
    return r["answer"][: len(r["answer"]) - len(end)]


def score(paths, before):
    rs = [json.loads(l) for p in paths for l in open(p)]
    same = {}
    if before:
        for r in P.rows([before]):
            same[(r["lang"], r["history"], r["q"], r["seed"])] = r["answer"]
    for part in ("single", "chain", "plain"):
        mine = [r for r in rs if r["part"] == part]
        if not mine:
            continue
        c = collections.Counter()
        cut = []
        for r in mine:
            own = own_text(r)
            u = r["unread_parts"] or {}
            c["with the line"] += "line" in u
            c["with the field"] += bool(u)
            c["line in the wrong language"] += "line" in u and ("확인" in u["line"]) != (r["lang"] == "ko")
            c["more than one line"] += len(LINE.findall(r["answer"])) > 1
            c["line-like text by the model"] += bool(LINE.search(own))
            c["note to the model repeated"] += "could not read it.]" in own
            c["finish length"] += r["finish"] == "length"
            c["finish length with the line"] += r["finish"] == "length" and "line" in u
            c["streamed"] += r["stream"]
            c["streamed, line its own last delta"] += r["stream"] and "line" in u and r["last_delta"] == "\n\n" + u["line"]
            c["usage is not the engine's"] += r["usage"]["completion_tokens"] != r["stats"]["completion_tokens"]
            if not own or (part != "plain" and "line" not in u):
                print("LOOK", json.dumps(r, ensure_ascii=False))
            if part == "single" and same:
                c["model's text as before"] += same[(r["lang"], r["history"], r["q"], r["seed"])] == own
        # Tokens of the prompt before and its answer that the next turn had to read again.
        for a, b in zip(mine, mine[1:]):
            if b["turn"] == a["turn"] + 1:
                cut.append(a["stats"]["prompt_tokens"] + a["stats"]["completion_tokens"] - b["stats"]["reused_tokens"])
        print(f"{part}: {len(mine)} answers; " + "; ".join(f"{k} {v}" for k, v in c.items()))
        if cut:
            print(f"  tokens of the turn before not reused: {dict(sorted(collections.Counter(cut).items()))}")


if __name__ == "__main__":
    a = sys.argv[1:]
    before = None
    if "--before" in a:
        i = a.index("--before")
        before = a[i + 1]
        del a[i : i + 2]
    if a[:1] == ["run"] and len(a) == 3 and a[1] in ("single", "chain", "plain"):
        run(a[1], a[2])
    elif a[:1] == ["score"] and len(a) > 1:
        score(a[1:], before)
    else:
        sys.exit(__doc__)
