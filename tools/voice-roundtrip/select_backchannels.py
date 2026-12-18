#!/usr/bin/env python3
"""select_backchannels.py <work-dir> <out-dir>     writes backchannels.tsv and background.tsv

The recordings of experiment 2 that must not stop the machine.

backchannels.tsv: short real utterances that are not a request to stop: backchannels ("네,",
"아,", "그렇구나") for experiment 2. Common Voice has almost no recordings of a
bare "네", so most are cut from the front of a longer sentence that starts with
one ("네, 알아요." -> "네,"): the cut ends at the first pause of 60 ms or more.
A cut is kept only when the CPU recognizer hears the expected word in it and
the speech in it is 0.15 to 1.2 s long. Whole sentences that are themselves a
backchannel are kept as they are. Nobody listened to choose them.

background.tsv: someone else talking in the room. Validated sentences that are
not questions, 3 to 7 s long, one per speaker, none of them in clips.tsv; the
first 20 in file-name order. They are played 15 dB below the user.
"""
import csv, hashlib, re, sys
from pathlib import Path

import numpy as np
import sherpa_onnx

import audio

W, OUT = Path(sys.argv[1]), Path(sys.argv[2])
HERE = Path(__file__).resolve().parent
# "네 " without a comma is usually "your", so a word needs a comma after it unless it is an exclamation.
FIRST = re.compile(r"^(?:(네|예|응|음|아|어|오|그럼|그래|아이고|하긴|글쎄)[,.!]|(응|음|오|아이고|글쎄)) ")
WHOLE = {"그렇구나", "그렇습니다.", "그래서.", "네, 알아요.", "그럼요 확실하죠"}


def rows(name):
    with open(W / f"data/cv/{name}.tsv", encoding="utf-8") as f:
        return list(csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE))


def loud(a):
    n = audio.RATE // 50
    f = a[:len(a) // n * n].reshape(-1, n)
    db = 20 * np.log10(np.sqrt((f ** 2).mean(1)) + 1e-6)
    return db > max(np.percentile(db, 10) + 12, np.percentile(db, 99) - 25)


def first_word(a):
    """(start, end) in seconds of the sound before the first pause of >= 60 ms."""
    on = loud(a)
    idx = np.nonzero(on)[0]
    if not len(idx):
        return None
    s = idx[0]
    i = s
    while i < len(on):
        if not on[i:i + 3].any():
            return s * 0.02, i * 0.02
        i += 1
    return None


asr = sherpa_onnx.OfflineRecognizer.from_sense_voice(
    model=str(W / "models/sensevoice/model.int8.onnx"), tokens=str(W / "models/sensevoice/tokens.txt"),
    num_threads=4, language="ko", use_itn=True)


def hear(a):
    s = asr.create_stream()
    s.accept_waveform(audio.RATE, a)
    asr.decode_stream(s)
    return re.sub(r"[^가-힣]", "", s.result.text)


out = open(OUT / "backchannels.tsv", "w", encoding="utf-8")
print("clip\tstart\tend\tsha256\tsentence\theard", file=out)
seen = set()
for split in ("test", "dev", "train"):
    for r in sorted(rows(split), key=lambda r: r["path"]):
        text = r["sentence"].strip()
        if int(r["up_votes"]) <= int(r["down_votes"]) or r["path"] in seen:
            continue
        p = W / "data/cv/clips" / r["path"]
        if text in WHOLE:
            a = audio.load(p)
            on = np.nonzero(loud(a))[0]
            if not len(on):
                continue
            cut = (max(0.0, on[0] * 0.02 - 0.05), min(len(a) / audio.RATE, (on[-1] + 1) * 0.02 + 0.05))
            want = re.sub(r"[^가-힣]", "", text)
        elif (m := FIRST.match(text)):
            a = audio.load(p)
            fw = first_word(a)
            if not fw or not 0.15 <= fw[1] - fw[0] <= 1.2:
                print(f"skip {r['path']} {text[:12]} first word {fw}", file=sys.stderr)
                continue
            cut = (max(0.0, fw[0] - 0.05), fw[1] + 0.03)
            want = m.group(1) or m.group(2)
        else:
            continue
        piece = a[int(cut[0] * audio.RATE):int(cut[1] * audio.RATE)]
        got = hear(piece)
        if not got or not (got.startswith(want[:1]) and len(got) <= len(want) + 2):
            print(f"skip {r['path']} want {want} heard {got!r}", file=sys.stderr)
            continue
        seen.add(r["path"])
        print(r["path"], f"{cut[0]:.2f}", f"{cut[1]:.2f}", hashlib.sha256(p.read_bytes()).hexdigest(), text, got, sep="\t", file=out)
out.close()

with open(HERE / "clips.tsv", encoding="utf-8") as f:
    asked = {r["clip"] for r in csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE)}
ms = {r["clip"]: int(r["duration[ms]"]) for r in rows("clip_durations")}
out = open(OUT / "background.tsv", "w", encoding="utf-8")
print("clip\tstart\tend\tsha256\tsentence", file=out)
speakers, n = set(), 0
for split in ("test", "dev", "train"):
    for r in sorted(rows(split), key=lambda r: r["path"]):
        text = r["sentence"].strip()
        if (n >= 20 or text.endswith("?") or r["path"] in asked or r["path"] in seen or r["client_id"] in speakers
                or not 3000 <= ms[r["path"]] <= 7000 or int(r["up_votes"]) <= int(r["down_votes"])):
            continue
        p = W / "data/cv/clips" / r["path"]
        a = audio.load(p)
        on = np.nonzero(loud(a))[0]
        if not len(on):
            continue
        speakers.add(r["client_id"])
        n += 1
        print(r["path"], f"{on[0] * 0.02:.2f}", f"{(on[-1] + 1) * 0.02:.2f}", hashlib.sha256(p.read_bytes()).hexdigest(),
              text, sep="\t", file=out)
out.close()
