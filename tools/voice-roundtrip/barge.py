#!/usr/bin/env python3
"""barge.py <work-dir> <out.jsonl> [--configs 0.5b,gateway] [--per-cell 10] [--blocks 2] [--baseline 3]

Experiment 2 of docs/EVAL.md: does the machine stop at once when the user talks
over it, and does it answer the next request at once? The guest image is not
changed. A long answer is asked for and spoken phrase by phrase as in
roundtrip.py; while it comes, a real recording is played into the VAD:

  interrupt     a question from clips.tsv, at the user's level
  backchannel   "네,", "그렇구나" (backchannels.tsv), at the user's level
  background    someone else's sentence (background.tsv), 15 dB lower

The recording starts as the request goes out (the prompt is being processed),
when the first phrase starts playing, or 3 s after that (the middle of the
answer); prompts are 64, 512 or 2048 tokens. The client stops talking once the
VAD has heard speech for 0.3 s without a break. Then it closes the connection,
which is the only way to cancel in the API, and at once sends the next
request: the same conversation, the part of the answer that was heard, and the
interrupting question as the user's next message (its text, not an ASR
result). For the built-in engine /v1/llmos/status is polled to see when the
cancelled generation really ended and what it had done.

"Usual" next-turn times come from the same two-turn conversation without an
interruption: the whole answer is generated, then the next question is sent.
Every VAD verdict is written down, so other stop rules can be computed
afterwards (barge_report.py). One JSON object per line.
"""
import argparse, csv, http.client, json, os, queue, random, re, signal, socket, sys, threading, time
from pathlib import Path

import numpy as np

import audio
import roundtrip as rt
from bargein import decide, heard, phase
from phrases import Splitter, play

HERE = Path(__file__).resolve().parent
clock = rt.clock
LENGTHS = (64, 512, 2048)
CUTS = ("prefill", "first", "middle")
KINDS = ("interrupt", "backchannel", "background")
SYSTEM = "당신은 음성 비서입니다. 한국어로 말하듯이 답하세요. 목록, 기호, 이모지는 쓰지 마세요."
ASK = "다음 글을 읽고 무슨 내용인지 자세히 설명해 주세요.\n\n"
MAX_TOKENS = 256         # long enough to still be talking 3 s into the answer
NEXT_TOKENS = 32
MIN_SPEECH = 0.3         # the stop rule used live
VAD_SILENCE = 0.1        # a pause this long ends a run of speech
MIDDLE = 3.0             # "middle of the answer": this long after the first sound
MISS = 2.0               # an interruption not stopped this long after the speech ended is missed
USER_DB = -26.0          # level of the user's speech (dBFS of the loud frames)
BACKGROUND_DB = -15.0    # someone else, relative to the user
LEAD = 0.3               # seconds of each recording before its speech that are played too


def sound_level(a):
    n = audio.RATE // 50
    f = a[:len(a) // n * n].reshape(-1, n)
    db = 20 * np.log10(np.sqrt((f ** 2).mean(1)) + 1e-6)
    loud = db > max(np.percentile(db, 10) + 12, np.percentile(db, 99) - 25)
    return 10 * np.log10((10 ** (db[loud] / 10)).mean()), np.nonzero(loud)[0]


def material(work, name, cut=None, db=USER_DB):
    """A recording at a given level: (samples, speech start, speech end) in seconds."""
    a = audio.load(work / "data/cv/clips" / name)
    if cut:
        a = a[int(cut[0] * audio.RATE):int(cut[1] * audio.RATE)]
    lvl, loud = sound_level(a)
    a = (a * 10 ** ((db - lvl) / 20)).astype(np.float32)
    return a, loud[0] * 0.02, (loud[-1] + 1) * 0.02


def read_tsv(p):
    with open(p, encoding="utf-8") as f:
        return list(csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE))


class Voice(rt.Speech):
    """Only the TTS of roundtrip.Speech: no ASR here."""

    def __init__(self, work, threads=4):
        from supertonic import TTS
        m = work / "models"
        self._tts = TTS(model="supertonic-2", model_dir=m / "supertonic-2", auto_download=False, intra_op_num_threads=threads)
        self._voice = self._tts.get_voice_style("F1")
        self.vad_model = m / "silero_vad.onnx"


class Stream:
    """A streaming chat request read on its own thread; abort() closes the connection."""

    def __init__(self, messages, max_tokens, model, on_piece=None):
        body = {"stream": True, "max_tokens": max_tokens, "temperature": 0, "stream_options": {"include_usage": True},
                "messages": messages}
        if model:
            body["model"] = model
        self.on_piece, self.pieces = on_piece, []
        self.first = self.stats = self.usage = self.error = self.end = None
        self.finished = self.aborted = False
        self.done = threading.Event()
        self.c = http.client.HTTPConnection("127.0.0.1", rt.PORT, timeout=300)
        self.c.request("POST", "/v1/chat/completions", json.dumps(body).encode(), {"content-type": "application/json"})
        self.sent = clock()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        try:
            res = self.c.getresponse()
            if res.status != 200:
                raise RuntimeError(f"HTTP {res.status}: {res.read(300)}")
            for raw in res:
                if not raw.startswith(b"data:"):
                    continue
                data = raw[5:].strip()
                if data == b"[DONE]":
                    self.finished = True
                    return
                j = json.loads(data)
                if "error" in j:
                    raise RuntimeError(str(j["error"]))
                self.stats, self.usage = j.get("llmos") or self.stats, j.get("usage") or self.usage
                for ch in j.get("choices", []):
                    if piece := ch["delta"].get("content"):
                        t = clock()
                        if self.first is None:
                            self.first = t
                        self.pieces.append((t, piece))
                        if self.on_piece:
                            self.on_piece(t, piece)
            raise RuntimeError("stream ended without [DONE]")
        except Exception as e:      # noqa: BLE001 - recorded, and expected after abort()
            if not self.aborted:
                self.error = repr(e)
        finally:
            self.end = clock()
            self.done.set()

    def text(self):
        return "".join(p for _, p in self.pieces)

    def abort(self):
        self.aborted = True
        try:
            self.c.sock.shutdown(socket.SHUT_RDWR)
        except (OSError, AttributeError):
            pass
        self.c.close()


def status():
    c = http.client.HTTPConnection("127.0.0.1", rt.PORT, timeout=10)
    try:
        c.request("GET", "/v1/llmos/status")
        return json.load(c.getresponse())
    finally:
        c.close()


def requests_done(s):
    return s["engine"].get("totals", {}).get("requests", 0)


def wait_idle(builtin, limit=180):
    if not builtin:
        time.sleep(0.5)
        return
    t0 = clock()
    while clock() - t0 < limit:
        e = status()["engine"]
        if not e.get("busy") and not e.get("queued"):
            return
        time.sleep(0.1)
    raise SystemExit("engine still busy")


class Texts:
    """Context passages of a given length in tokens, each starting at a
    different sentence so that no two prompts share more than the system part."""

    def __init__(self, work):
        rows = read_tsv(work / "data/cv/validated.tsv")
        self.pool = [r["sentence"].strip() for r in rows if not r["sentence"].strip().endswith("?")]
        self.overhead, self.per_token = 40, 1.5

    def passage(self, start, chars):
        out, i = [], start
        while sum(len(s) + 1 for s in out) < chars:
            out.append(self.pool[i % len(self.pool)])
            i += 1
        return " ".join(out)[:max(chars, 1)]

    def messages(self, start, tokens):
        chars = max(1, round((tokens - self.overhead) * self.per_token))
        return [{"role": "system", "content": SYSTEM}, {"role": "user", "content": ASK + self.passage(start, chars)}]

    def calibrate(self, model):
        """Tokens of the fixed part and characters per token of the passages, from the guest."""
        seen = []
        for chars in (20, 3000):
            msgs = [{"role": "system", "content": SYSTEM},
                    {"role": "user", "content": ASK + self.passage(len(self.pool) // 2 + chars, chars)}]
            s = Stream(msgs, 1, model)
            s.done.wait(300)
            if not s.usage:
                raise SystemExit(f"calibration failed: {s.error}")
            seen.append((chars, s.usage["prompt_tokens"]))
        (c1, t1), (c2, t2) = seen
        self.per_token = (c2 - c1) / (t2 - t1)
        self.overhead = t1 - c1 / self.per_token
        return {"overhead_tokens": self.overhead, "chars_per_token": self.per_token, "points": seen}


def baseline(texts, start, tokens, follow, model):
    """The usual next turn: the whole answer, then the next question."""
    msgs = texts.messages(start, tokens)
    s1 = Stream(msgs, MAX_TOKENS, model)
    s1.done.wait(600)
    if s1.error or not s1.finished:
        return {"error": s1.error or "first turn did not finish"}
    msgs2 = msgs + [{"role": "assistant", "content": s1.text()}, {"role": "user", "content": follow}]
    s2 = Stream(msgs2, NEXT_TOKENS, model)
    s2.done.wait(600)
    return {"first_ttft": s1.first - s1.sent, "first_stats": s1.stats, "next_ttft": s2.first and s2.first - s2.sent,
            "next_stats": s2.stats, "next_usage": s2.usage, "error": s2.error}


def event(voice, texts, ev, mat, model, builtin):
    a, on, off, follow = mat
    msgs = texts.messages(ev["start"], ev["tokens"])
    todo, spoken, cut_off, first_ready = queue.Queue(), [], threading.Event(), threading.Event()
    split = Splitter()

    def speak():
        while (p := todo.get()) is not None:
            if cut_off.is_set():
                continue
            text, _ = voice.speakable(p[1])
            if not re.search(r"\w", text):
                continue
            secs = voice.tts(text)
            if cut_off.is_set():
                continue
            spoken.append((text, secs, clock()))
            first_ready.set()

    def on_piece(t, piece):
        for p in split.feed(piece):
            todo.put((t, p))

    worker = threading.Thread(target=speak, daemon=True)
    worker.start()
    before = requests_done(status()) if builtin else None
    s = Stream(msgs, MAX_TOKENS, model, on_piece)
    r = {}
    if ev["cut"] == "prefill":
        onset = s.sent
    else:
        flushed = False
        while not first_ready.wait(0.05):
            if s.done.is_set() and not flushed:
                for p in split.flush():
                    todo.put((clock(), p))
                flushed = True
            elif flushed and todo.empty():
                time.sleep(0.5)
                if not first_ready.is_set():
                    break
        if not spoken:
            s.abort()
            todo.put(None)
            return {"error": s.error or "no sound"}
        onset = spoken[0][2] + (MIDDLE if ev["cut"] == "middle" else 0.0)
    # Play the recording into the VAD in real time so that its speech starts at onset.
    vad = audio.make_vad(voice.vad_model, VAD_SILENCE)
    lead = min(on, LEAD)
    wins = audio.windows(a[int((on - lead) * audio.RATE):], 0.0)
    pad = int((MISS + 0.5) * audio.RATE / audio.WINDOW)
    t0 = onset - lead
    trace, stop, nxt, poll, helpers = [], None, {}, {}, []
    for i in range(len(wins) + pad):
        due = t0 + (i + 1) * audio.WINDOW / audio.RATE
        if (d := due - clock()) > 0:
            time.sleep(d)
        w = wins[i] if i < len(wins) else np.zeros(audio.WINDOW, np.float32)
        vad.accept_waveform(w)
        db = float(20 * np.log10(np.sqrt((w ** 2).mean()) + 1e-6))
        trace.append((round(due - onset, 3), int(vad.is_speech_detected()), round(db, 1)))
        if stop is None and decide(trace, MIN_SPEECH) is not None:
            stop = clock()
            cut_off.set()
            snap = list(spoken)
            starts, _ = play([(t, secs) for _, secs, t in snap])
            pieces = len(s.pieces)
            running = not s.done.is_set()
            s.abort()
            closed = clock()
            r.update(stop=stop - onset, closed_after=closed - stop, phase=phase(stop, s.first, starts, [(x, y) for x, y, _ in snap]),
                     generating=running, pieces_before_stop=pieces, heard=heard([(x, y) for x, y, _ in snap], starts, stop),
                     sound_started=bool(starts) and starts[0] < stop,
                     sound_left=max(0.0, (starts[-1] + snap[-1][1] - stop)) if snap else 0.0)
            if builtin:
                helpers.append(threading.Thread(target=watch, args=(before, closed, poll), daemon=True))
            if ev["kind"] == "interrupt":
                helpers.append(threading.Thread(target=next_turn, args=(msgs, r["heard"], follow, model, closed, nxt), daemon=True))
            for h in helpers:
                h.start()
        if i >= len(wins) and due - onset > off - on + MISS:
            break
    if stop is None:
        r.update(stopped=False, generating=not s.done.is_set(), pieces_before_stop=len(s.pieces))
        s.abort()
    else:
        r["stopped"] = True
    todo.put(None)
    worker.join(30)
    for h in helpers:
        h.join(600)
        if h.is_alive():
            r["error"] = "next turn or status poll did not finish"
    r.update(first_token=s.first and s.first - s.sent, first_sound=spoken[0][2] - s.sent if spoken else None,
             onset_after_send=onset - s.sent, speech_seconds=off - on, trace=trace, next=nxt or None, server=poll or None,
             cancelled_tokens=len(s.pieces))
    return r


def watch(before, closed, out):
    """Polls the status until the cancelled generation is counted as done."""
    try:
        while clock() - closed < 300:
            st = status()
            if requests_done(st) > before:
                out.update(ended_after_close=clock() - closed, last=st["engine"].get("last_generation"))
                return
            time.sleep(0.02)
        out["error"] = "not done after 300 s"
    except (OSError, http.client.HTTPException, ValueError) as e:
        out["error"] = repr(e)


def next_turn(msgs, heard_text, follow, model, closed, out):
    m = msgs + ([{"role": "assistant", "content": heard_text}] if heard_text else []) + [{"role": "user", "content": follow}]
    try:
        s = Stream(m, NEXT_TOKENS, model)
        s.done.wait(600)
        out.update(sent_after_close=s.sent - closed, ttft=s.first and s.first - s.sent, stats=s.stats, usage=s.usage,
                   error=s.error, answer=s.text())
    except (OSError, http.client.HTTPException) as e:
        out["error"] = repr(e)


def plan(per_cell, seed=2):
    evs, n = [], 0
    for kind in KINDS:
        count = per_cell if kind == "interrupt" else per_cell // 2
        for cut in CUTS:
            for tokens in LENGTHS:
                for _ in range(count):
                    evs.append({"kind": kind, "cut": cut, "tokens": tokens})
    random.Random(seed).shuffle(evs)
    used = {k: 0 for k in KINDS}
    for i, e in enumerate(evs):
        e.update(id=i, start=i * 37 + 11, nth=used[e["kind"]])   # start: first sentence of the passage
        used[e["kind"]] += 1
    return evs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("work", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("--configs", default="0.5b,gateway")
    ap.add_argument("--per-cell", type=int, default=10)
    ap.add_argument("--blocks", type=int, default=2)
    ap.add_argument("--block", type=int, help="run only this one of the blocks (0 is the first), to take turns with another image")
    ap.add_argument("--baseline", type=int, default=3, help="usual next turns per prompt length, per block")
    ap.add_argument("--limit", type=int, default=0, help="only this many events per block (a smoke test)")
    o = ap.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("terminated"))
    work = o.work.resolve()
    (work / "logs").mkdir(exist_ok=True)
    asks = read_tsv(HERE / "clips.tsv")
    bcs = read_tsv(HERE / "backchannels.tsv")
    bgs = read_tsv(HERE / "background.tsv")
    for row in asks + bcs + bgs:
        assert rt.sha256(work / "data/cv/clips" / row["clip"]) == row["sha256"], row["clip"]
    mats = {"interrupt": [material(work, r["clip"]) + (r["sentence"],) for r in asks],
            "backchannel": [material(work, r["clip"], (float(r["start"]), float(r["end"]))) + (None,) for r in bcs],
            "background": [material(work, r["clip"], db=USER_DB + BACKGROUND_DB) + (None,) for r in bgs]}
    names = {"interrupt": [r["clip"] for r in asks], "backchannel": [r["clip"] for r in bcs], "background": [r["clip"] for r in bgs]}
    voice, texts = Voice(work), Texts(work)
    for p in ("안녕하세요.", "왼쪽에 있습니다.", "오늘은 간단한 요리를 해보세요."):
        voice.tts(p)
    out = open(o.out, "w", encoding="utf-8")

    def emit(type_, **kw):
        out.write(json.dumps(rt.rounded({"type": type_, **kw}), ensure_ascii=False) + "\n")
        out.flush()

    b = work / "repo/build"
    emit("meta", started=time.strftime("%Y-%m-%dT%H:%M:%S%z"),
         commit=os.popen(f"git -C {HERE} rev-parse HEAD").read().strip(),
         kernel_sha256=rt.sha256(b / "asterinas/aster-nix-osdk-bin"), initramfs_sha256=rt.sha256(b / "initramfs.cpio.gz"),
         configs={k: {"guest_gb": v[0], "vcpus": v[1], "volume": v[2], "cmdline": v[3]} for k, v in rt.CONFIGS.items()},
         system_prompt=SYSTEM, ask=ASK, max_tokens=MAX_TOKENS, next_tokens=NEXT_TOKENS, min_speech=MIN_SPEECH,
         vad_silence=VAD_SILENCE, middle=MIDDLE, miss=MISS, user_db=USER_DB, background_db=BACKGROUND_DB,
         available_mb=rt.meminfo("MemAvailable") >> 10)
    evs = plan(o.per_cell)
    configs = o.configs.split(",")
    follows = [r["sentence"] for r in asks]
    for blk in range(o.blocks) if o.block is None else [o.block]:
        part = evs[blk::o.blocks][:o.limit or None]
        order = configs[blk % len(configs):] + configs[:blk % len(configs)]
        for config in order:
            builtin = config != "gateway"
            g = rt.Guest(work, config)
            try:
                boot, st = g.wait_ready()
                for q in ("안녕하세요?", "지금 몇 시예요?"):
                    rt.chat(q, g.model, lambda *_: None)
                emit("guest", block=blk, config=config, ready_s=boot, status=st, **g.cgroup())
                emit("calibration", block=blk, config=config, **texts.calibrate(g.model))
                for tokens in LENGTHS:
                    for k in range(o.baseline):
                        n = 100_000 + blk * 1000 + tokens + k * 7
                        r = baseline(texts, n, tokens, follows[(n * 3) % len(follows)], g.model)
                        emit("baseline", block=blk, config=config, tokens=tokens, **r)
                        wait_idle(builtin)
                for ev in part:
                    g.check()
                    m = mats[ev["kind"]]
                    j = ev["nth"] % len(m)
                    load = os.getloadavg()[0]
                    r = event(voice, texts, ev, m[j], g.model, builtin)
                    emit("event", block=blk, config=config, clip=names[ev["kind"]][j], load1=load,
                         available_mb=rt.meminfo("MemAvailable") >> 10, **ev, **r)
                    nx = r.get("next") or {}
                    print(blk, config, ev["id"], ev["kind"], ev["cut"], ev["tokens"], r.get("phase"),
                          *(f"{k}={v:.2f}" for k, v in (("stop", r.get("stop")), ("ttft2", nx.get("ttft"))) if v is not None),
                          r.get("error", ""), flush=True)
                    wait_idle(builtin)
            finally:
                g.stop()
    emit("end", finished=time.strftime("%Y-%m-%dT%H:%M:%S%z"))
    print("DONE", flush=True)


if __name__ == "__main__":
    main()
