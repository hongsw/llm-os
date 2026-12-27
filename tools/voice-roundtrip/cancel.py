#!/usr/bin/env python3
"""cancel.py speed|next|kv <work-dir> <out.jsonl> [--build DIR] [--config 0.5b] [--args "..."] [-n N]

What closing the connection in the middle of a prompt costs, without speech
(barge.py measures the conversation). One guest at a time, one JSON object per
line. --build is the directory with the image (default <work-dir>/repo/build),
--args are extra kernel arguments.

  speed  boots once. N times: asks with a new 2048-token prompt, closes the
         connection 0.3-3.3 s later and polls the status every 10 ms until the
         engine is idle. Then uninterrupted requests: prompt speed, first token
         and generation speed at 512 and 2048 tokens.
  next   N times each: asks with a new 2048-token prompt, closes the connection
         0.3-3.3 s later and at once sends the same conversation with one more
         question ("same"), or a short request of another one ("other"). The
         first needs the rest of the cancelled prompt, the second does not.
  kv     is the KV cache right after a cancel? N conversations of two turns at
         temperature 0, each in a guest that was just booted: undisturbed, and
         with both prompts cancelled halfway and asked again ("cancelled").
         The answers must be the same text. "shifted" is the control: nothing
         is cancelled, but a short request comes first, so the prompt is cut
         into batches at other places.
"""
import argparse, json, os, sys, time
from pathlib import Path

import barge
import roundtrip as rt

clock = rt.clock


def idle():
    e = barge.status()["engine"]
    return None if e["busy"] or e["queued"] else e


def cancel_after(msgs, wait, model, tokens=64):
    """Sends, closes after `wait` seconds, waits for idle: (seconds from close to idle, last generation, had a token)."""
    s = barge.Stream(msgs, tokens, model)
    time.sleep(max(0.0, s.sent + wait - clock()))
    had = s.first is not None
    s.abort()
    closed = clock()
    while not (e := idle()):
        time.sleep(0.01)
    return clock() - closed, e["last_generation"], had


def ask(msgs, tokens, model):
    s = barge.Stream(msgs, tokens, model)
    s.done.wait(600)
    if s.error:
        raise SystemExit(s.error)
    return s


def boot(work, config, args):
    gb, cpus, vol, _, model = rt.CONFIGS[config]
    rt.CONFIGS[config] = (gb, cpus, vol, args, model)
    g = rt.Guest(work, config)
    g.wait_ready()
    return g


def speed(o, texts, emit):
    g = boot(o.work, o.config, o.args.split())
    try:
        ask([{"role": "user", "content": "안녕하세요?"}], 8, g.model)
        texts.calibrate(g.model)
        for i in range(o.n):
            wait = 0.3 + 3.0 * i / max(o.n - 1, 1)
            late, last, had = cancel_after(texts.messages(o.seed + 37 * i, 2048), wait, g.model)
            emit("cancel", wait=wait, idle_after_close=late, first_token_before=had, last=last)
        for i in range(max(o.n // 3, 2)):
            for tokens in (512, 2048):
                s = ask(texts.messages(o.seed + 5000 + 37 * i + tokens, tokens), 32, g.model)
                emit("full", tokens=tokens, ttft=s.first - s.sent, stats=s.stats)
    finally:
        g.stop()


def next_request(o, texts, emit):
    g = boot(o.work, o.config, o.args.split())
    try:
        ask([{"role": "user", "content": "안녕하세요?"}], 8, g.model)
        texts.calibrate(g.model)
        for i in range(2 * o.n):
            kind, k = ("same", "other")[i % 2], i // 2
            wait = 0.3 + 3.0 * k / max(o.n - 1, 1)
            msgs = texts.messages(o.seed + 37 * i, 2048)
            s = barge.Stream(msgs, 64, g.model)
            time.sleep(max(0.0, s.sent + wait - clock()))
            had = s.first is not None
            s.abort()
            follow = {"role": "user", "content": f"{k + 1}번째 질문이에요. 지금 뭐라고 했어요?"}
            n = ask(msgs + [follow] if kind == "same" else [msgs[0], follow], 8, g.model)
            emit("next", request=kind, wait=wait, first_token_before=had, ttft=n.first - n.sent, stats=n.stats)
    finally:
        g.stop()


def kv(o, texts, emit):
    follow = "방금 글에서 가장 중요한 점을 한 문장으로 말해 주세요."

    def session(i, cancels=False, first=None):
        """One conversation of two turns in a guest that was just booted."""
        msgs = texts.messages(o.seed + 37 * i, 1500)
        g, out = boot(o.work, o.config, o.args.split()), []
        try:
            if first:
                ask([msgs[0], {"role": "user", "content": first}], 1, g.model)
            for turn in (1, 2):
                c = cancel_after(msgs, 0.4 * turn + 0.35 * (i % 8), g.model) if cancels else None
                a = ask(msgs, 64, g.model)
                out.append({"answer": a.text(), "stats": a.stats, "cancelled": c and c[1], "token_before_close": c and c[2]})
                # A long second question, so that its prompt can be cancelled too.
                msgs = msgs + [{"role": "assistant", "content": a.text()},
                               {"role": "user", "content": texts.passage(o.seed + 9000 + 37 * i, 1500) + "\n\n" + follow}]
        finally:
            g.stop()
        return out

    texts.overhead, texts.per_token = 64, 1.33     # no calibration request: it would fill the cache
    for i in range(o.n):
        clean = session(i)
        for kind, other in (("cancelled", session(i, cancels=True)), ("shifted", session(i, first="안녕하세요?"))):
            for turn, (x, y) in enumerate(zip(clean, other), 1):
                same = x["answer"] == y["answer"]
                emit("kv", against=kind, i=i, turn=turn, same=same, clean=x, other=y)
                print(i, kind, turn, "same" if same else "DIFFERENT", flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("what", choices=("speed", "next", "kv"))
    ap.add_argument("work", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("--build", type=Path)
    ap.add_argument("--config", default="0.5b")
    ap.add_argument("--args", default="")
    ap.add_argument("--seed", type=int, default=20_000)
    ap.add_argument("-n", type=int, default=9)
    o = ap.parse_args()
    o.work = o.work.resolve()
    (o.work / "logs").mkdir(exist_ok=True)
    build = (o.build or o.work / "repo/build").resolve()
    os.environ["B"] = str(build)
    texts = barge.Texts(o.work)
    with open(o.out, "a", encoding="utf-8") as f:
        def emit(kind, **row):
            row = {"type": kind, "config": o.config, "args": o.args, "build": build.name, "load1": os.getloadavg()[0], **row}
            print(json.dumps(rt.rounded(row), ensure_ascii=False), file=f, flush=True)
        emit("meta", what=o.what, seed=o.seed, started=time.strftime("%Y-%m-%dT%H:%M:%S%z"),
             initramfs_sha256=rt.sha256(build / "initramfs.cpio.gz"), kernel_sha256=rt.sha256(build / "asterinas/aster-nix-osdk-bin"),
             available_mb=rt.meminfo("MemAvailable") >> 10)
        {"speed": speed, "next": next_request, "kv": kv}[o.what](o, texts, emit)


if __name__ == "__main__":
    sys.exit(main())
