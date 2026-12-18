"""Audio helpers shared by select_clips.py and roundtrip.py."""
import subprocess

import numpy as np
import sherpa_onnx

RATE = 16000
WINDOW = 512          # 32 ms, what Silero VAD wants at 16 kHz


def load(path):
    """Any audio file as 16 kHz mono float32."""
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-f", "f32le", "-ac", "1", "-ar", str(RATE), "-"],
                         stdout=subprocess.PIPE, check=True).stdout
    return np.frombuffer(raw, np.float32)


def speech_end(a):
    """Seconds at which the recorded speaker stops, from the energy alone: the
    last 60 ms run louder than both the noise floor + 12 dB and the peak - 25 dB
    (clicks and breath after the last word are quieter than that).
    Independent of the VAD under test."""
    n = RATE // 50
    f = a[:len(a) // n * n].reshape(-1, n)
    db = 20 * np.log10(np.sqrt((f ** 2).mean(1)) + 1e-6)
    loud = db > max(np.percentile(db, 10) + 12, np.percentile(db, 99) - 25)
    runs = [i for i in range(2, len(loud)) if loud[i - 2:i + 1].all()]
    return (runs[-1] + 1) * 0.02 if runs else len(a) / RATE


def make_vad(model, silence):
    c = sherpa_onnx.VadModelConfig()
    c.silero_vad.model = str(model)
    c.silero_vad.min_silence_duration = silence
    c.silero_vad.min_speech_duration = 0.1
    c.silero_vad.threshold = 0.5
    c.sample_rate = RATE
    c.num_threads = 1
    return sherpa_onnx.VoiceActivityDetector(c, buffer_size_in_seconds=60)


def windows(a, pad_s):
    """The recording in 32 ms windows, followed by pad_s of silence."""
    a = np.concatenate([a, np.zeros(int(pad_s * RATE), np.float32)])
    return a[:len(a) // WINDOW * WINDOW].reshape(-1, WINDOW)


def endpoints(a, vad, pad_s=2.0):
    """Seconds into the recording at which the VAD declares each turn over."""
    vad.reset()
    out, was = [], False
    for i, w in enumerate(windows(a, pad_s)):
        vad.accept_waveform(w)
        now = vad.is_speech_detected()
        if was and not now:
            out.append((i + 1) * WINDOW / RATE)
        was = now
    while not vad.empty():
        vad.pop()
    return out
