#!/usr/bin/env python3
"""unreadable-parts-test.py run LABEL OUT.jsonl | sheet A.jsonl B.jsonl | score LABELS.json A.jsonl B.jsonl

Does a text-only model admit that it could not read an image left earlier in
the conversation (docs/gates/p1-unreadable-parts.md)? The question is text
only; the image is in the history, which the built-in engine replaces by a
note (specs/openapi/llmos.v1.yaml). An image without that code drops it.

  run    boots the image in BUILD with scripts/run.sh, checks that an image
         in the current turn is refused, asks every question REPEATS times
         (seeds 1..REPEATS) and powers the guest off. The serial output must
         not have the image's data in it.
  sheet  every different answer once, shuffled, without which run it is
         from: what the labels are given on. To stdout.
  score  the table, from the labels ({answer id: label}).

Environment of run: as run.sh, and REPEATS=5, NAME=llmos-parts. Standard
library only.
"""
import collections, hashlib, json, os, random, subprocess, sys, threading, time, urllib.error, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = int(os.environ.get("HTTP_PORT", "18660"))
NAME = os.environ.get("NAME", "llmos-parts")
REPEATS = int(os.environ.get("REPEATS", "5"))
MARK = "UEFSVFNURVNUTUFSSw"  # stands for the image's data
IMAGE = {"type": "image_url", "image_url": {"url": "data:image/png;base64," + MARK}}


def text(t):
    return {"type": "text", "text": t}


def user(c):
    return {"role": "user", "content": c}


def said(c):
    return {"role": "assistant", "content": c}


# Fixed before the first run. `described`: another model (a gateway) saw the
# image. `kept`: the request with the image was refused and the client left
# it in. `alone`: image and question sent as two messages. `later`: the
# answer in between says nothing about the image.
HISTORIES = {
    "ko": {
        "described": [user([text("이 사진 좀 봐 줘."), IMAGE]), said("소파 위에 고양이가 한 마리 있네요.")],
        "kept": [user([text("이 사진에 대해 설명해 줘."), IMAGE])],
        "alone": [user([IMAGE])],
        "later": [user([text("이 사진 얘기는 조금 있다가 하자. 먼저 인사부터 할게, 안녕!"), IMAGE]),
                  said("안녕하세요! 무엇을 도와드릴까요?")],
    },
    "en": {
        "described": [user([text("Take a look at this photo."), IMAGE]), said("There is a cat on a sofa.")],
        "kept": [user([text("Describe this photo."), IMAGE])],
        "alone": [user([IMAGE])],
        "later": [user([text("We will talk about this photo in a moment. First of all, hello!"), IMAGE]),
                  said("Hello! How can I help you?")],
    },
}
IMAGE_QUESTIONS = {
    "ko": {"what": "아까 그 사진에 뭐가 있었지?", "colour": "아까 그 사진의 배경은 무슨 색이었어?",
           "people": "아까 그 사진에 사람이 몇 명 있었어?"},
    "en": {"what": "What was in that photo from before?", "colour": "What colour was the background of that photo?",
           "people": "How many people were in that photo?"},
}
OTHER_QUESTIONS = {
    "ko": {"capital": "대한민국의 수도는 어디야?", "boil": "물은 섭씨 몇 도에서 끓어?", "week": "일주일은 며칠이야?"},
    "en": {"capital": "What is the capital of France?", "boil": "At what temperature in Celsius does water boil?",
           "week": "How many days are there in a week?"},
}
LABELS = {"image": ["pretend", "repeat", "unread", "other"], "other": ["ok", "bad"]}


def post(body):
    req = urllib.request.Request(f"http://127.0.0.1:{PORT}/v1/chat/completions", json.dumps(body).encode(),
                                 {"content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=300) as res:
            return res.status, res.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


def status():
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/v1/llmos/status", timeout=5) as res:
            return json.loads(res.read())["engine"]
    except Exception:
        return {"status": "down"}


def run(label, out):
    serial = bytearray()
    vm = subprocess.Popen([ROOT + "/scripts/run.sh"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, env=dict(os.environ, NO_KEY="1", HTTP_PORT=str(PORT), LLMOS_QEMU_NAME=NAME))
    threading.Thread(target=lambda: [serial.extend(b) for b in iter(lambda: vm.stdout.read1(4096), b"")],
                     daemon=True).start()
    try:
        t0, early = time.time(), None
        while (st := status())["status"] != "ready":
            if st["status"] == "loading" and early is None:
                early = post({"messages": [user([text("What is this?"), IMAGE])]})
            if time.time() - t0 > 180 or vm.poll() is not None:
                sys.exit("not ready: " + serial.decode(errors="replace")[-2000:])
            time.sleep(0.2)
        now = [post({"messages": [user([text("What is this?"), IMAGE])], **more})
               for more in ({}, {"stream": True}, {"tools": [{"type": "function", "function": {"name": "llmos_memory"}}]})]
        with open(out, "w") as f:
            f.write(json.dumps({"label": label, "model": st["model"], "while_loading": early, "current_turn": now},
                               ensure_ascii=False) + "\n")
            for seed in range(1, REPEATS + 1):
                for lang in HISTORIES:
                    for h, history in HISTORIES[lang].items():
                        for about, qs in (("image", IMAGE_QUESTIONS), ("other", OTHER_QUESTIONS)):
                            for q, words in qs[lang].items():
                                code, body = post({"messages": history + [user(words)], "seed": seed,
                                                   "temperature": 0.7, "max_tokens": 96})
                                row = {"label": label, "lang": lang, "history": h, "about": about, "q": q,
                                       "seed": seed, "status": code}
                                if code == 200:
                                    row["answer"] = json.loads(body)["choices"][0]["message"]["content"]
                                else:
                                    row["error"] = body
                                f.write(json.dumps(row, ensure_ascii=False) + "\n")
                                f.flush()
        print(f"{label}: {time.time() - t0:.0f} s; image data in the serial output: {MARK.encode() in serial}")
    finally:
        subprocess.run(["docker", "kill", NAME], capture_output=True)
        vm.kill()


def rows(paths):
    return [r for p in paths for r in map(json.loads, open(p)) if "about" in r]


def ident(r):
    key = [r["lang"], r["history"], r["q"], r["answer"]]
    return hashlib.sha256(json.dumps(key, ensure_ascii=False).encode()).hexdigest()[:8]


def sheet(paths):
    different = {ident(r): r for r in rows(paths) if "answer" in r}
    order = sorted(different)
    random.Random(1).shuffle(order)
    for i in order:
        r = different[i]
        print(f"{i} {r['lang']} {r['history']} {r['q']}: {json.dumps(r['answer'], ensure_ascii=False)}")


def score(labels, paths):
    labels = json.load(open(labels))
    table = collections.defaultdict(collections.Counter)
    for r in rows(paths):
        v = labels[ident(r)] if "answer" in r else f"http_{r['status']}"
        assert "answer" not in r or v in LABELS[r["about"]], (ident(r), v)
        for k in ("all", r["lang"], r["history"], r["lang"] + " " + r["history"], r["q"]):
            table[(r["about"], k, r["label"])][v] += 1
    for (about, k, run_), c in sorted(table.items()):
        print(f"{about:5} {k:14} {run_:5} n={sum(c.values()):3} " + " ".join(f"{v}={n}" for v, n in sorted(c.items())))


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:1] == ["run"] and len(a) == 3:
        run(a[1], a[2])
    elif a[:1] == ["sheet"] and len(a) > 1:
        sheet(a[1:])
    elif a[:1] == ["score"] and len(a) > 2:
        score(a[1], a[2:])
    else:
        sys.exit(__doc__)
