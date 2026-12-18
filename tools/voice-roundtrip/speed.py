#!/usr/bin/env python3
"""speed.py <work-dir> [config] [rounds]     (default: 0.5b, 2 rounds)

Generation speed of a built-in guest, to tell apart what slows it down during
the round trip: guest RAM backed by a file or anonymous, TTS idle or busy on the
same CPU. Same requests everywhere, the two kinds of RAM take turns."""
import os, statistics, sys, threading, time
from pathlib import Path

import roundtrip as rt

ASKS = ["오늘은 무엇을 먹으면 좋을까요? 이유도 말해 주세요.", "비가 오는 날에 할 만한 일을 설명해 주세요.",
        "책을 읽으면 왜 좋은가요? 자세히 말해 주세요."]


def ask(q, speech):
    stop = threading.Event()

    def talk():
        while not stop.is_set():
            speech.tts("오늘은 간단한 요리를 해보세요. 계란말이나 토스트를 만들면 좋겠어요.")

    t = threading.Thread(target=talk)
    if speech:
        t.start()
        time.sleep(0.3)
    try:
        stats, _ = rt.chat(q, None, lambda *_: None)
    finally:
        stop.set()
        if speech:
            t.join()
    return stats["completion_tokens_per_s"]


def main():
    work = Path(sys.argv[1]).resolve()
    config = sys.argv[2] if len(sys.argv) > 2 else "0.5b"
    rounds = int(sys.argv[3]) if len(sys.argv) > 3 else 2
    speech, seen = rt.Speech(work), {}
    for n in range(rounds):
        for ram in (("file", "anon") if n % 2 == 0 else ("anon", "file")):
            os.environ["RAM"] = ram
            g = rt.Guest(work, config)
            try:
                g.wait_ready()
                ask("안녕하세요?", None)
                for tts in (False, True):
                    v = [ask(q, speech if tts else None) for q in ASKS for _ in range(2)]
                    g.check()
                    seen.setdefault((ram, tts), []).extend(v)
                    print(f"round {n} ram={ram} tts={'busy' if tts else 'idle'} tok/s {[round(x) for x in v]} load {os.getloadavg()[0]:.1f}", flush=True)
            finally:
                g.stop()
    for (ram, tts), v in sorted(seen.items()):
        print(f"median ram={ram} tts={'busy' if tts else 'idle'}: {statistics.median(v):.1f} tok/s ({min(v):.0f}-{max(v):.0f}, n={len(v)})")


if __name__ == "__main__":
    main()
