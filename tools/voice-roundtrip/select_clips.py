#!/usr/bin/env python3
"""select_clips.py <work-dir> > clips.tsv

Chooses the 50 recordings and marks where each speaker stops talking. The rule:
validated Korean Common Voice clips whose sentence ends in "?", 1.5 to 8 s long,
more up than down votes; speakers take turns giving one clip each, in file-name
order, until there are 50. Recordings cut off while there is still sound (less
than 0.1 s of quiet at the end) are skipped: their end cannot be marked. Speakers get a running number, not their client_id.
"""
import collections, csv, hashlib, sys
from pathlib import Path

import audio

W = Path(sys.argv[1])


def rows(name):
    with open(W / f"data/cv/{name}.tsv", encoding="utf-8") as f:
        return list(csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE))


ms = {r["clip"]: int(r["duration[ms]"]) for r in rows("clip_durations")}
by = collections.OrderedDict()
for split in ("test", "dev", "train"):
    for r in sorted(rows(split), key=lambda r: r["path"]):
        if r["sentence"].strip().endswith("?") and 1500 <= ms[r["path"]] <= 8000 and int(r["up_votes"]) > int(r["down_votes"]):
            by.setdefault(r["client_id"], []).append((split, r))
picked = []
while len(picked) < 50 and any(by.values()):
    for n, q in enumerate(by.values(), 1):
        while q and len(picked) < 50:
            split, r = q.pop(0)
            a = audio.load(W / "data/cv/clips" / r["path"])
            if audio.speech_end(a) < len(a) / audio.RATE - 0.1:
                picked.append((f"S{n:02}", split, r))
                break
vad = audio.make_vad(W / "models/silero_vad.onnx", 0.5)
print("clip\tspeaker\tgender\tage\tseconds\tspeech_end\tsha256\tsentence")
for spk, split, r in picked:
    p = W / "data/cv/clips" / r["path"]
    a = audio.load(p)
    end = audio.speech_end(a)
    print(r["path"], spk, r["gender"] or "-", r["age"] or "-", f"{len(a) / audio.RATE:.2f}", f"{end:.2f}",
          hashlib.sha256(p.read_bytes()).hexdigest(), r["sentence"].strip(), sep="\t")
    ep = audio.endpoints(a, vad)
    print(f"{spk} end {end:.2f} vad {[round(e, 2) for e in ep]} of {len(a) / audio.RATE:.2f}", file=sys.stderr)
