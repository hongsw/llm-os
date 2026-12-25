"""Pure logic of the round trip: cutting a token stream into speakable phrases
and playing the synthesized pieces back on a simulated sound card. Standard
library only, so it can be tested anywhere (test_phrases.py)."""
import re

FIRST_WRAP = 12   # characters after which the first phrase may end at a space
NEXT_WRAP = 30    # the same for every later phrase
COMMA_MIN = 4     # a comma ends the first phrase only after this many characters
_NOISE = re.compile(r"[*_#`~|<>\[\]{}\"“”]|[\U0001F000-\U0001FFFF\u2600-\u27BF\uFE0F\u200D]")
_WORD = re.compile(r"[0-9A-Za-z가-힣]")
_FILLER = re.compile(r"^(네|예|음+|어+|아+|글쎄요?|그럼요|물론이죠|물론입니다|알겠습니다|좋습니다|좋아요|"
                     r"안녕하세요|잠시만요|확인해 ?볼게요|죄송합니다|죄송하지만|미안합니다)[\s,.!?~…]*$")


def clean(text):
    return re.sub(r"\s+", " ", _NOISE.sub("", text)).strip()


def is_filler(phrase):
    """True when a phrase carries no answer yet ("네,", "글쎄요.")."""
    return bool(_FILLER.match(phrase.strip()))


class Splitter:
    """feed() returns the phrases completed by a piece of text, flush() the rest."""

    def __init__(self, first_wrap=FIRST_WRAP, comma_min=COMMA_MIN):
        self.buf = ""
        self.count = 0
        self.first_wrap, self.comma_min = first_wrap, comma_min

    def _cut(self):
        wrap = NEXT_WRAP if self.count else self.first_wrap
        for i, c in enumerate(self.buf):
            head = self.buf[:i + 1]
            if not _WORD.search(head):
                continue
            size = len(clean(head))
            if c in "?!。…\n":
                return i + 1
            if c == ".":
                # "3.5": wait for the next character when a digit comes before.
                if not (i and self.buf[i - 1].isdigit()):
                    return i + 1
                if i + 1 < len(self.buf) and not self.buf[i + 1].isdigit():
                    return i + 1
            if c in ",;:" and size >= (wrap if self.count else self.comma_min) and not (i and self.buf[i - 1].isdigit()):
                return i + 1
            if c == " " and size >= wrap:
                return i + 1
        return 0

    def feed(self, piece):
        self.buf += piece
        out = []
        while (n := self._cut()):
            phrase, self.buf = clean(self.buf[:n]), self.buf[n:]
            out.append(phrase)
            self.count += 1
        return out

    def flush(self):
        phrase, self.buf = clean(self.buf), ""
        if not _WORD.search(phrase):
            return []
        self.count += 1
        return [phrase]


def play(chunks):
    """chunks: [(ready time, seconds of audio)], in order. Returns the start time
    of every chunk and the silences forced on the listener because the next
    chunk was not ready when the buffer ran out."""
    starts, gaps, end = [], [], None
    for ready, seconds in chunks:
        start = ready if end is None else max(end, ready)
        if end is not None and start > end:
            gaps.append(start - end)
        starts.append(start)
        end = start + seconds
    return starts, gaps


def percentile(values, p):
    """Linear interpolation between closest ranks, as numpy does by default."""
    v = sorted(values)
    if not v:
        return float("nan")
    k = (len(v) - 1) * p / 100
    lo = int(k)
    return v[lo] + (v[min(lo + 1, len(v) - 1)] - v[lo]) * (k - lo)
