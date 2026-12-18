"""Pure logic of experiment 2 (barge-in): when the client decides that the user
is talking over the machine, what the user had heard by then, and in which part
of the answer the cut fell. Standard library only (test_bargein.py)."""
import math


def decide(trace, min_speech, min_db=-math.inf):
    """trace: [(seconds, speech, dB)] for every VAD window, in order; speech is
    the VAD's verdict after that window. The machine stops once speech louder
    than min_db has lasted min_speech without a break. Returns that time or None."""
    run = None
    for t, speech, db in trace:
        if speech and db >= min_db:
            if run is None:
                run = t
            if t - run >= min_speech:
                return t
        else:
            run = None
    return None


def heard(spoken, starts, t_stop):
    """The text the listener had heard when playback stopped at t_stop.
    spoken: [(text, seconds of audio)], starts: when each piece began playing.
    A piece cut short is kept up to the last space before the share of its
    characters that matches the share of its time that was played."""
    out = []
    for (text, secs), start in zip(spoken, starts):
        if start >= t_stop:
            break
        if start + secs <= t_stop:
            out.append(text)
            continue
        part = text[:int(len(text) * (t_stop - start) / secs)]
        if " " in part:
            out.append(part[:part.rindex(" ")])
        break
    return " ".join(out)


def phase(t_stop, first_token, starts, spoken):
    """Where the cut fell: before any token ("prefill"), while the first piece
    is playing or about to ("first"), or later ("later")."""
    if first_token is None or t_stop < first_token:
        return "prefill"
    if not starts or t_stop < starts[0] + spoken[0][1]:
        return "first"
    return "later"
