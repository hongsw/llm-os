#!/usr/bin/env python3
"""roundtrip.py <work-dir> <out.jsonl> [--clips N] [--blocks N] [--configs 7b,0.5b,gateway]
                [--asr cpu,gpu] [--variants base,short,quiet,both]

Experiment 1 of docs/EVAL.md: how long after a person stops talking does the
machine start talking, and which stage takes the time. The guest image is not
changed; everything but the chat completion happens in this process on the host:

  recording (real time) -> VAD -> ASR -> POST /v1/chat/completions (SSE)
     -> first phrase -> TTS -> simulated sound card

Every recording goes through three guests (built-in 7B, built-in 0.5B, gateway)
with two ASR settings (cpu, gpu). Only one guest runs at a time, so the clips
are cut into blocks and the guests take turns, in a different order every block.
All times are one monotonic clock and are written relative to the moment the
speaker stopped (speech_end in clips.tsv). Writes one JSON object per turn, a
"meta" object first and a "guest" object per boot.
"""
import argparse, csv, ctypes, glob, hashlib, http.client, json, os, platform, queue, re, signal, subprocess, sys, threading, time
from pathlib import Path

import numpy as np

import audio
from phrases import COMMA_MIN, FIRST_WRAP, Splitter, is_filler, play

HERE = Path(__file__).resolve().parent
PORT = 18181
MIN_AVAILABLE_KB = 4_000_000     # stop our guest long before earlyoom (10%) looks for a victim
SPARE_GB = 2                     # host memory to leave beside a guest, with the speech models already loaded
MAX_TOKENS = 96
SILENCE = 0.3                    # seconds of quiet that end a turn (0.5 until 2026-12-26)
SYSTEM = "당신은 음성 비서입니다. 한국어로 한두 문장으로 짧게, 말하듯이 답하세요. 목록, 기호, 이모지는 쓰지 마세요."
CONFIGS = {
    # name: (guest GB, vCPUs, volume, kernel arguments, model name in the request)
    "7b": (10, 6, "model-7b.raw", [], None),
    "0.5b": (3, 6, "model.raw", [], None),
    "gateway": (1, 2, None, ["llmos.upstream=http://10.0.2.2:8282/v1", "llmos.upstream_model=decision"], None),
    # The reference configuration, 3072 MB and 2 vCPUs. The engine takes one thread per vCPU unless
    # it is told otherwise; scripts/mkusb.sh tells it 1. Not run unless named in --configs.
    "0.5b-2cpu": (3, 2, "model.raw", ["llmos.threads=2"], None),
    "0.5b-2cpu-1t": (3, 2, "model.raw", ["llmos.threads=1"], None),
}
DEFAULT_CONFIGS = "7b,0.5b,gateway"
VARIANTS = {
    # name: (seconds of quiet that end a turn, first phrase: break at a space after N characters, at a comma after M)
    # The names are those of the 2026-12-25 run: "base" was the default then (0.5 s), "quiet" is the default now.
    "base": (0.5, FIRST_WRAP, COMMA_MIN),
    "short": (0.5, 6, 2),         # first phrase at the first comma or after about two words (option only)
    "quiet": (SILENCE, FIRST_WRAP, COMMA_MIN),
    "both": (SILENCE, 6, 2),
}
DEFAULT_VARIANT = "quiet"
clock = time.perf_counter


def meminfo(key):
    with open("/proc/meminfo") as f:
        return next(int(l.split()[1]) for l in f if l.startswith(key + ":"))


def sha256(p):
    with open(p, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


class Guest:
    def __init__(self, work, config):
        self.gb, self.cpus, vol, args, self.model = CONFIGS[config]
        if (free := meminfo("MemAvailable") / 2**20) < self.gb + SPARE_GB:
            # With less the guest boots but its pages are evicted all the time: 0.3 tok/s was measured.
            raise SystemExit(f"{config} needs {self.gb + SPARE_GB} GB available on the host, there is {free:.1f} GB")
        self.name = "llmos-voice-" + config.replace(".", "")
        self.log = open(work / f"logs/{self.name}.log", "ab")
        self.log_start = self.log.seek(0, os.SEEK_END)
        vol = str(work / "repo/build" / vol) if vol else "-"
        self.t0 = clock()
        self.proc = subprocess.Popen([HERE / "guest.sh", self.name, str(self.gb), str(self.cpus), str(PORT), vol, *args],
                                     stdin=subprocess.PIPE, stdout=self.log, stderr=subprocess.STDOUT,
                                     env=dict(os.environ, W=str(work), LIMIT=f"{self.gb + 1}g"))
        self.done = threading.Event()
        self.low = None
        threading.Thread(target=self._watch, daemon=True).start()

    def _watch(self):
        while not self.done.wait(0.5):
            free = meminfo("MemAvailable")
            if free < MIN_AVAILABLE_KB:
                self.low = free
                subprocess.run(["docker", "kill", self.name], capture_output=True)
                return

    def check(self):
        if self.low:
            raise SystemExit(f"stopped the guest: only {self.low} kB available on the host")
        if self.proc.poll() is not None:
            raise SystemExit(f"{self.name} exited, see its log")

    def wait_ready(self, limit=600):
        while clock() - self.t0 < limit:
            self.check()
            try:
                c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=5)
                c.request("GET", "/v1/llmos/status")
                s = json.load(c.getresponse())
                if s["engine"]["status"] == "ready":
                    return clock() - self.t0, s
            except (OSError, http.client.HTTPException, ValueError, KeyError):
                pass
            time.sleep(0.3)
        raise SystemExit(f"{self.name} not ready after {limit} s")

    def boot_line(self):
        """The guest's "LLMOS model_ready ..." line of this boot: with two or more
        inference threads it says which CPUs they are on. None for a gateway."""
        with open(self.log.name, "rb") as f:
            f.seek(self.log_start)
            m = re.search(rb"LLMOS model_ready[^\r\n]*", f.read())
        return m and m[0].decode()

    def cgroup(self):
        cid = subprocess.run(["docker", "inspect", "-f", "{{.Id}}", self.name], capture_output=True, text=True).stdout.strip()
        d = Path(f"/sys/fs/cgroup/system.slice/docker-{cid}.scope")
        stat = dict(l.split() for l in (d / "memory.stat").read_text().splitlines())
        cpu = dict(l.split() for l in (d / "cpu.stat").read_text().splitlines())
        return {"memory_mb": int((d / "memory.current").read_text()) >> 20, "refault_file": int(stat["workingset_refault_file"]),
                "majfault": int(stat["pgmajfault"]), "cpu_s": int(cpu["usage_usec"]) / 1e6}

    def stop(self):
        self.done.set()
        subprocess.run(["docker", "kill", self.name], capture_output=True)
        self.proc.wait()
        self.log.close()


class Speech:
    """The host-side models. One TTS engine and one thread for it, like a client."""

    def __init__(self, work, threads=4, gpu=True):
        import sherpa_onnx
        for lib in sorted(glob.glob(str(Path(sys.prefix) / "lib/python*/site-packages/nvidia/*/lib/*.so.*"))):
            ctypes.CDLL(lib, mode=ctypes.RTLD_GLOBAL)
        from faster_whisper import WhisperModel
        from supertonic import TTS
        m = work / "models"
        self.vads = {q: audio.make_vad(m / "silero_vad.onnx", q) for q in sorted({v[0] for v in VARIANTS.values()})}
        self.vad = self.vads[SILENCE]
        self._cpu = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            model=str(m / "sensevoice/model.int8.onnx"), tokens=str(m / "sensevoice/tokens.txt"),
            num_threads=threads, language="ko", use_itn=True)
        self._gpu = gpu and WhisperModel(str(m / "whisper-turbo"), device="cuda", compute_type="int8_float16")
        self._tts = TTS(model="supertonic-2", model_dir=m / "supertonic-2", auto_download=False, intra_op_num_threads=threads)
        self._voice = self._tts.get_voice_style("F1")

    def asr(self, kind, a):
        if kind == "cpu":
            s = self._cpu.create_stream()
            s.accept_waveform(audio.RATE, a)
            self._cpu.decode_stream(s)
            return s.result.text.strip()
        segs, _ = self._gpu.transcribe(a, language="ko", beam_size=1, without_timestamps=True, condition_on_previous_text=False)
        return "".join(s.text for s in segs).strip()

    def speakable(self, text):
        """The text without characters the voice cannot read, and how many those were."""
        bad = set(self._tts.model.text_processor.validate_text(text)[1])
        return "".join(c for c in text if c not in bad).strip(), sum(c in bad for c in text)

    def tts(self, text):
        """Seconds of audible audio: the silence the model puts before the first
        sound is cut off, so that "ready" is the moment the listener hears it."""
        w, _ = self._tts.synthesize(text, voice_style=self._voice, lang="ko")
        w = w.squeeze()
        rate = self._tts.sample_rate
        n = rate // 50
        f = w[:len(w) // n * n].reshape(-1, n)
        db = 20 * np.log10(np.sqrt((f ** 2).mean(1)) + 1e-6)
        loud = np.nonzero(db > db.max() - 35)[0]
        # Keep at most 0.1 s after the last sound: the pause between phrases.
        return (min(len(w), (loud[-1] + 6) * n) - loud[0] * n) / rate


def listen(a, speech_end, vad):
    """Plays the recording into the VAD in real time. Returns the clock time at
    which the speaker stopped, the time the turn was declared over, the audio up
    to then, and how often the VAD gave up while the speaker was still talking."""
    vad.reset()
    wins = audio.windows(a, 3.0)
    start, was, early, over = clock(), False, 0, None
    for i, w in enumerate(wins):
        pos = (i + 1) * audio.WINDOW / audio.RATE
        if (d := start + pos - clock()) > 0:
            time.sleep(d)
        vad.accept_waveform(w)
        now = vad.is_speech_detected()
        if was and not now:
            over = (clock(), i + 1)
            if pos >= speech_end:
                break
            early += 1
        was = now
    while not vad.empty():
        vad.pop()
    if over is None:
        return start + speech_end, None, None, early
    return start + speech_end, over[0], wins[:over[1]].reshape(-1), early


def chat(text, model, on_piece):
    """One streaming request, read line by line. on_piece(time, content)."""
    body = {"stream": True, "max_tokens": MAX_TOKENS, "temperature": 0, "stream_options": {"include_usage": True},
            "messages": [{"role": "system", "content": SYSTEM}, {"role": "user", "content": text}]}
    if model:
        body["model"] = model
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=120)
    try:
        c.request("POST", "/v1/chat/completions", json.dumps(body).encode(), {"content-type": "application/json"})
        res = c.getresponse()
        if res.status != 200:
            raise RuntimeError(f"HTTP {res.status}: {res.read(300)}")
        stats, usage = None, None
        for raw in res:
            if not raw.startswith(b"data:"):
                continue
            data = raw[5:].strip()
            if data == b"[DONE]":
                return stats, usage
            j = json.loads(data)
            if "error" in j:
                raise RuntimeError(str(j["error"]))
            stats, usage = j.get("llmos") or stats, j.get("usage") or usage
            for ch in j.get("choices", []):
                if piece := ch["delta"].get("content"):
                    on_piece(clock(), piece)
        raise RuntimeError("stream ended without [DONE]")
    finally:
        c.close()


def turn(speech, kind, clip, a, model, variant=DEFAULT_VARIANT):
    silence, first_wrap, comma_min = VARIANTS[variant]
    said, over, heard, early = listen(a, float(clip["speech_end"]), speech.vads[silence])
    r = {"clip": clip["clip"], "speaker": clip["speaker"], "asr": kind, "variant": variant, "early_endpoints": early}
    if over is None:
        return dict(r, error="no speech detected")
    text = speech.asr(kind, heard)
    t_asr = clock()
    r.update(endpoint=over - said, asr_done=t_asr - said, heard=text)
    if not text:
        return dict(r, error="empty transcript")

    todo, spoken, pieces, unreadable, split = queue.Queue(), [], [], [], Splitter(first_wrap, comma_min)

    def speak():
        while (p := todo.get()) is not None:
            t = clock()
            text, dropped = speech.speakable(p[1])
            unreadable.append(dropped)
            if not re.search(r"\w", text):
                continue
            secs = speech.tts(text)
            spoken.append({"text": text, "phrase": p[0] - said, "tts_start": t - said, "ready": clock() - said, "seconds": secs})

    def on_piece(t, piece):
        pieces.append((t, piece))
        for p in split.feed(piece):
            todo.put((t, p))

    worker = threading.Thread(target=speak)
    worker.start()
    try:
        stats, usage = chat(text, model, on_piece)
        for p in split.flush():
            todo.put((clock(), p))
    except (OSError, RuntimeError, http.client.HTTPException, ValueError) as e:
        return dict(r, error=repr(e))
    finally:
        todo.put(None)
        worker.join()
    r["answer"] = "".join(p for _, p in pieces)
    # The upstream model sometimes answers with the bare text "[DONE]": no answer.
    if not spoken or r["answer"].strip() == "[DONE]":
        return dict(r, error="no answer")
    starts, gaps = play([(s["ready"], s["seconds"]) for s in spoken])
    for s, t in zip(spoken, starts):
        s["play"] = t
    real = next((s for s in spoken if not is_filler(s["text"])), None)
    r.update(first_token=pieces[0][0] - said, first_phrase=spoken[0]["phrase"], first_audio=starts[0],
             answer_audio=real and real["play"], last_token=pieces[-1][0] - said, chunks=len(pieces),
             gaps=gaps, spoken=spoken, unreadable=sum(unreadable), llmos=stats, usage=usage)
    return r


def rounded(x):
    if isinstance(x, float):
        return round(x, 4)
    if isinstance(x, dict):
        return {k: rounded(v) for k, v in x.items()}
    return [rounded(v) for v in x] if isinstance(x, list) else x


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("work", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("--clips", type=int, default=50)
    ap.add_argument("--blocks", type=int, default=5)
    ap.add_argument("--configs", default=DEFAULT_CONFIGS)
    ap.add_argument("--asr", default="cpu,gpu")
    ap.add_argument("--variants", default=DEFAULT_VARIANT)
    o = ap.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("terminated"))   # so that the guest is stopped too
    work = o.work.resolve()
    (work / "logs").mkdir(exist_ok=True)
    with open(HERE / "clips.tsv", encoding="utf-8") as f:
        clips = list(csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE))[:o.clips]
    sound = {}
    for c in clips:
        p = work / "data/cv/clips" / c["clip"]
        assert sha256(p) == c["sha256"], p
        sound[c["clip"]] = audio.load(p)
    kinds, variants = o.asr.split(","), o.variants.split(",")
    speech = Speech(work, gpu="gpu" in kinds)
    for kind in kinds:          # first calls are slower than all others
        for c in clips[:3]:
            speech.asr(kind, sound[c["clip"]])
    for p in ("안녕하세요.", "왼쪽에 있습니다.", "오늘은 간단한 요리를 해보세요."):
        speech.tts(p)

    out = open(o.out, "w", encoding="utf-8")

    def emit(kind, **kw):
        out.write(json.dumps(rounded({"type": kind, **kw}), ensure_ascii=False) + "\n")
        out.flush()

    b = work / "repo/build"
    cpu = next(l.split(":")[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name"))
    emit("meta", started=time.strftime("%Y-%m-%dT%H:%M:%S%z"), host_cpu=cpu, host_kernel=platform.release(),
         gpu=subprocess.run(["nvidia-smi", "--query-gpu=name,memory.used,memory.total", "--format=csv,noheader"],
                            capture_output=True, text=True).stdout.strip(),
         commit=subprocess.run(["git", "rev-parse", "HEAD"], cwd=HERE, capture_output=True, text=True).stdout.strip(),
         kernel_sha256=sha256(b / "asterinas/aster-nix-osdk-bin"), initramfs_sha256=sha256(b / "initramfs.cpio.gz"),
         configs={k: {"guest_gb": v[0], "vcpus": v[1], "volume": v[2], "cmdline": v[3]} for k, v in CONFIGS.items()},
         system_prompt=SYSTEM, max_tokens=MAX_TOKENS, endpoint_silence_s=SILENCE, asr=kinds,
         variants={v: dict(zip(("silence_s", "first_wrap", "comma_min"), VARIANTS[v])) for v in variants})
    configs = o.configs.split(",")
    for n in range(o.blocks):
        part = clips[n::o.blocks]
        order = configs[n % len(configs):] + configs[:n % len(configs)]
        for config in order:
            g = Guest(work, config)
            try:
                boot, status = g.wait_ready()
                # Warm-up, not reported: first network use after boot, system prompt into the KV cache.
                for q in ("안녕하세요?", "지금 몇 시예요?"):
                    chat(q, g.model, lambda *_: None)
                emit("guest", block=n, config=config, ready_s=boot, boot_line=g.boot_line(), status=status, **g.cgroup())
                # Variants change only what the host does, so they share one boot and take turns.
                # Each variant runs the whole block before the next, so no request repeats the one before it.
                runs = [(k, v) for k in (kinds if n % 2 == 0 else kinds[::-1])
                        for v in variants[n % len(variants):] + variants[:n % len(variants)]]
                for kind, variant in runs:
                    for c in part:
                        g.check()
                        load, before = os.getloadavg()[0], g.cgroup()
                        r = turn(speech, kind, c, sound[c["clip"]], g.model, variant)
                        after = g.cgroup()
                        emit("turn", block=n, config=config, load1=load, available_mb=meminfo("MemAvailable") >> 10,
                             guest_refaults=after["refault_file"] - before["refault_file"], guest_mb=after["memory_mb"],
                             guest_cpu_s=after["cpu_s"] - before["cpu_s"], **r)
                        print(n, config, kind, variant, c["speaker"], *(f"{k}={r[k]:.2f}" for k in
                              ("endpoint", "asr_done", "first_token", "first_phrase", "first_audio") if k in r),
                              r.get("error", ""), r.get("heard"), "->", r.get("answer"), flush=True)
            finally:
                g.stop()
    emit("end", finished=time.strftime("%Y-%m-%dT%H:%M:%S%z"))
    print("DONE", flush=True)


if __name__ == "__main__":
    main()
