#!/usr/bin/env python3
"""sound-test.py            (BUILD=build, about a minute)

Sound on linux-min, with QEMU's virtual sound cards: does it play and record,
how fast does it stop, and what can the sound process still do?

Needs a BUILD made for it, with the example app that this drives:
  scripts/build-app.sh examples/apps/sound $BUILD/apps
  SOUND=1 scripts/build-linux-min.sh $BUILD
  SOUND=1 UI=none APPS=$BUILD/apps BUILD=$BUILD scripts/build.sh initramfs

Boots four machines at once and stops them:
  main    the microphone allowed for the test (llmos.test_microphone=1), an HD
          Audio card and a USB one. The microphone hears a synthetic tone; what
          is played goes to a file, which is looked at and deleted. No sound
          of anybody is used, kept or printed. The host's sound is not touched
          (builder/qemu-sound.Dockerfile).
  stops   the microphone's stops are timed here, with one that hears silence.
  usual   without that setting: the microphone must not open.
  screen  with it, but with a screen: must not open either.
Exits 1 when something is wrong. LIMIT_MS=100: the longest a stop may take,
measured from the request to the last sound (a virtual card's buffer included)
and to the answer.
REPEATS=10. Standard library only.
"""
import array, http.client, json, math, os, secrets, shutil, socket, statistics, subprocess, sys, threading, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.abspath(os.environ.get("BUILD", ROOT + "/build"))
OUT = BUILD + "/sound-test"
LIMIT = float(os.environ.get("LIMIT_MS", "100"))
REPEATS = int(os.environ.get("REPEATS", "10"))
MIC_HZ = 700
ADMIN = secrets.token_hex(16)
KEY = secrets.token_hex(16)
bad = []


def check(ok, what):
    print(("ok    " if ok else "WRONG ") + what, flush=True)
    if not ok:
        bad.append(what)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class VM:
    def __init__(self, name, sound, cmdline, image="llmos-qemu"):
        self.port, self.name = free_port(), "llmos-sound-test-%d-%s" % (os.getpid(), name)
        env = dict(os.environ, BUILD=BUILD, KERNEL="linux-min-sound", MODEL_IMG="", HTTP_PORT=str(self.port), MEM="1G", API_KEY=KEY,
                   LLMOS_QEMU_NAME=self.name, QEMU_SOUND=sound, SOUND_TEST=OUT,
                   LLMOS_QEMU_DOCKER="1", LLMOS_QEMU_IMAGE=image)
        self.log = open("%s/%s.log" % (OUT, name), "wb")
        self.p = subprocess.Popen([ROOT + "/scripts/run.sh", "llmos.admin_token=" + ADMIN, *cmdline], env=env, cwd=ROOT,
                                  stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)

    def call(self, method, path, body=None, admin=False):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=70)
        h = {"content-type": "application/json", "authorization": "Bearer " + KEY, **({"x-llmos-admin-token": ADMIN} if admin else {})}
        c.request(method, path, json.dumps(body) if body is not None else None, h)
        r = c.getresponse()
        text = r.read()
        c.close()
        return r.status, json.loads(text)

    def app(self, path):
        return self.call("POST", "/apps/sound/" + path)

    def grant(self, kind, granted=True):
        s, b = self.call("POST", "/v1/llmos/devices/grants", {"app": "sound", "permission": kind, "granted": granted}, True)
        assert s == 200, b

    def ready(self, kinds):
        end = time.time() + 60
        while time.time() < end:
            try:
                s, b = self.call("GET", "/apps/sound/")
                if s == 200 and kinds <= {d["kind"] for d in b["devices"]}:
                    return b
            except (OSError, http.client.HTTPException, ValueError):
                pass
            if self.p.poll() is not None:
                break
            time.sleep(0.2)
        sys.exit("%s did not get ready: see %s" % (self.name, self.log.name))

    def stop(self):
        if self.p.poll() is None:
            self.p.terminate()
        subprocess.run(["docker", "rm", "-f", self.name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.p.wait()


class Qmp:
    def __init__(self, port):
        self.s = socket.create_connection(("127.0.0.1", port)).makefile("rwb", buffering=0)
        self.s.readline()
        self("qmp_capabilities")

    def __call__(self, cmd, **args):
        self.s.write(json.dumps({"execute": cmd, "arguments": args}).encode() + b"\n")
        while True:
            r = json.loads(self.s.readline())
            if "return" in r or "error" in r:
                return r


class Later(threading.Thread):
    """f() in a thread; .get() is what it returned."""

    def __init__(self, f):
        super().__init__(daemon=True)
        self.f = f
        self.start()

    def run(self):
        self.value = self.wrong = None
        try:
            self.value = self.f()
        except BaseException as e:
            self.wrong = e

    def get(self):
        self.join()
        if self.wrong:
            raise self.wrong
        return self.value


def samples(path, start=0):
    """The left channel of 16 bit stereo at 48 kHz."""
    with open(path, "rb") as f:
        f.seek(start)
        data = f.read()
    a = array.array("h")
    a.frombytes(data[: len(data) // 4 * 4])
    return a[::2]


def tone(a, rate=48000):
    """(hz, rms, seconds) of what is not silence."""
    loud = [i for i, x in enumerate(a) if abs(x) > 200]
    if not loud:
        return 0, 0, 0
    a = a[loud[0]: loud[-1] + 1]
    ups = sum(1 for x, y in zip(a, a[1:]) if x < 0 <= y)
    return round(ups * rate / len(a)), round(math.sqrt(sum(x * x for x in a) / len(a))), len(a) / rate


def size(path):
    return os.stat(path).st_size // 4 * 4


def last_sound(path, stop):
    """When the last sample that is not silence came out of the card: watched
    every half millisecond until `stop` is set."""
    at = None
    with open(path, "rb", buffering=0) as f:
        f.seek(size(path))
        while not stop.is_set():
            if any(f.read(1 << 20)):
                at = time.monotonic()
            time.sleep(0.0005)
    return at


# Nothing sounds in a speaker that is not there. This is how long the kernel
# takes to notice, while its transfers fail, plus what we add to that.
PULLED_LIMIT = 300


def report(what, ms, limit=LIMIT):
    ms = sorted(ms)
    check(ms[-1] <= limit, "%s: median %.1f ms, longest %.1f ms (%d times, limit %g)"
          % (what, statistics.median(ms), ms[-1], len(ms), limit))


def main_machine(vm, qmp, hda):
    b = vm.ready({"audio.input", "audio.output"})
    print("devices: " + ", ".join("%(id)s %(provider)s %(name)r" % d for d in b["devices"]))
    check(len([d for d in b["devices"] if d["kind"] == "audio.output"]) == 2, "both speakers are in the list")

    s, b = vm.app("listen?ms=100")
    check((s, b["error"]["code"]) == (403, "device_not_granted"), "no permission, no microphone")
    vm.grant("audio.input")
    vm.grant("audio.output")

    # Does it work?
    # QEMU's own microphone (its ALSA back end) stays silent once in about 20
    # times it is opened, so it gets three chances; the one of "stops", which
    # has no such back end, gets none.
    for _ in range(3):
        s, b = vm.app("listen?ms=2000")
        if s != 200 or b["samples"] > 16000:
            break
        print("        nothing from QEMU's microphone, again")
    check(s == 200 and abs(b["hz"] - MIC_HZ) < 15 and b["rms"] > 1000 and abs(b["samples"] / (b["last_at"] - b["first_at"]) * 1e6 - 16000) < 500,
          "records: heard %s Hz of %d, %s samples in 2 s, the first after %d ms, rms %s"
          % (b.get("hz"), MIC_HZ, b.get("samples"), (b["first_at"] - b["asked_at"]) / 1000, b.get("rms")))
    for rate, hz in ((24000, 440), (16000, 1000)):
        at = size(hda)
        s, b = vm.app("play?ms=1500&hz=%d&rate=%d&name=HDA" % (hz, rate))
        time.sleep(0.2)
        got = tone(samples(hda, at))
        check(s == 200 and b["played_ms"] == 1500 and abs(got[0] - hz) < 15 and abs(got[2] - 1.5) < 0.05 and got[1] > 3000,
              "plays at %d: %s, on the card %d Hz, rms %d, %.2f s" % (rate, b, *got))
    s, b = vm.app("play?ms=30&hz=440&name=HDA")
    check(s == 200 and b["played_ms"] == 30, "plays a very short sound: %s" % b)
    both = Later(lambda: vm.app("listen?ms=1000"))
    s, b = vm.app("play?ms=1000&hz=440&name=HDA")
    check(s == 200 and both.get()[0] == 200, "plays and records at once")
    use = Later(lambda: vm.app("play?ms=800&hz=440&name=HDA"))
    time.sleep(0.3)
    s, b = vm.app("play?ms=100&hz=440&name=HDA")
    check((s, b["error"]["code"]) == (409, "device_busy"), "one use at a time")
    use.get()

    # What the sound process may still do.
    use = Later(lambda: vm.app("listen?ms=800"))
    time.sleep(0.4)
    s, b = vm.call("GET", "/apps/sound/processes")
    for p in b["processes"]:
        print("        " + json.dumps(p))
    ok = all(p["uid"] == "901 901 901 901" and p["gid"] == "901 901 901 901" and p["groups"] == "" and int(p["caps"], 16) == 0
             and p["no_new_privs"] == "1" for p in b["processes"])
    check(ok and sorted(p["what"] for p in b["processes"]) == ["record", "watch"],
          "two sound processes: a user of their own, no capabilities, no new privileges")
    p = next(p for p in b["processes"] if p["what"] == "record")
    check(p["root"] == "/opt/sound/empty" and p["files"] == "3" and [f for f in p["open"] if f.startswith("/dev/snd/")] != [],
          "the one with the microphone sees an empty directory, has it open and can open nothing more")
    check(next(p for p in b["processes"] if p["what"] == "watch")["root"] == "/proc/asound", "the other sees /proc/asound only")
    # Both secrets of this machine are on its kernel command line.
    check(all(p["env"] == [] for p in b["processes"]), "neither got an environment variable of beam.smp")
    use.get()

    # How fast does it stop? On this machine's clock: when the card got its last sound.
    for how in ("stop", "revoke"):
        answer, silent = [], []
        for _ in range(REPEATS):
            use, end = Later(lambda: vm.app("play?ms=5000&hz=440&name=HDA")), threading.Event()
            time.sleep(0.3)
            seen = Later(lambda: last_sound(hda, end))
            time.sleep(0.05)
            asked = time.monotonic()
            s, b = vm.app(how + "?kind=audio.output&name=HDA")
            s2, played = use.get()
            time.sleep(0.2)
            end.set()
            assert s == 200 and s2 == 200 and played["stopped"] == {"stop": "stopped", "revoke": "revoked"}[how], (b, played)
            answer.append((b["answered_at"] - b["asked_at"]) / 1000)
            silent.append((seen.get() - asked) * 1000)
            assert silent[-1] > 0, "the card was not playing"
            if how == "revoke":
                vm.grant("audio.output")
        report("speaker, %s: until the answer" % how, answer)
        report("speaker, %s: until the last sound out of the card" % how, silent)

    # Pulled out. QEMU has no microphone that can be.
    gone = []
    for i in range(5):
        use = Later(lambda: (vm.app("play?ms=5000&hz=440&name=USB"), time.monotonic()))
        time.sleep(0.5)
        asked = time.monotonic()
        assert "return" in qmp("device_del", id="usbsnd")
        (s, b), at = use.get()
        gone.append((at - asked) * 1000)
        assert s == 200 and b["stopped"] == "removed" and 200 < b["played_ms"] < 1000, b
        s, b = vm.call("GET", "/v1/llmos/devices")
        assert len([d for d in b["data"] if d["kind"] == "audio.output"]) == 1, b
        time.sleep(0.2)
        qmp("device_add", driver="usb-audio", id="usbsnd", audiodev="usb", bus="xhci.0")
        end = time.time() + 5
        while len([d for d in vm.call("GET", "/v1/llmos/devices")[1]["data"] if d["kind"] == "audio.output"]) < 2:
            assert time.time() < end, "the USB speaker did not come back"
            time.sleep(0.05)
    report("speaker, pulled out: until the app is told", gone, PULLED_LIMIT)
    s, b = vm.app("play?ms=500&hz=440&name=USB")
    check(s == 200 and b["played_ms"] == 500, "plays on the USB card that came back: %s" % b)

    # Nothing is left behind.
    s, b = vm.call("GET", "/apps/sound/processes")
    check([p["what"] for p in b["processes"]] == ["watch"], "no sound process is left but the one that watches")


def microphone_stops(vm):
    vm.ready({"audio.input"})
    vm.grant("audio.input")
    # On the app's clock.
    for how in ("stop", "revoke"):
        answer, silent, after = [], [], 0
        for _ in range(REPEATS):
            use = Later(lambda: vm.app("listen?ms=5000"))
            time.sleep(0.5)
            s, b = vm.app(how + "?kind=audio.input")
            s2, heard = use.get()
            assert s == 200 and s2 == 200 and heard["ended"] == "stopped" and heard["samples"] > 0, (s, b, s2, heard)
            answer.append((b["answered_at"] - b["asked_at"]) / 1000)
            silent.append(max(heard["last_at"] - b["asked_at"], 0) / 1000)
            after += heard["last_at"] > b["answered_at"] + 1000
            if how == "revoke":
                s, b = vm.app("listen?ms=100")
                assert (s, b["error"]["code"]) == (403, "device_not_granted"), b
                vm.grant("audio.input")
        report("microphone, %s: until the answer" % how, answer)
        report("microphone, %s: until the last sound" % how, silent)
        check(after == 0, "microphone, %s: nothing after the answer" % how)


def refuses(vm, why):
    vm.ready({"audio.input"})
    vm.grant("audio.input")
    s, b = vm.app("listen?ms=100")
    check((s, b["error"].get("code")) == (403, "indicator_unavailable"), why)


def main():
    shutil.rmtree(OUT, ignore_errors=True)
    os.makedirs(OUT)
    second = array.array("h")
    for i in range(48000):
        second.extend([round(8000 * math.sin(2 * math.pi * MIC_HZ * i / 48000))] * 2)
    with open(OUT + "/mic.raw", "wb") as f:  # over and over
        f.write(second.tobytes() * 10)
    # Ours, although the container writes it as root.
    open(OUT + "/speaker.raw", "wb").close()
    subprocess.run(["docker", "build", "-q", "-t", "llmos-qemu", "-f", ROOT + "/builder/qemu.Dockerfile", ROOT + "/builder"],
                   check=True, stdout=subprocess.DEVNULL)
    subprocess.run(["docker", "build", "-q", "-t", "llmos-qemu-sound", "-f", ROOT + "/builder/qemu-sound.Dockerfile", ROOT + "/builder"],
                   check=True, stdout=subprocess.DEVNULL)
    qmp_port = free_port()
    way = "%s.frequency=48000,%s.channels=2,%s.format=s16,%s.try-poll=off"
    hda = ("-audiodev alsa,id=hda,in.dev=mic,out.dev=speaker,%s,%s,timer-period=2000,out.buffer-length=20000,out.period-length=5000"
           " -device ich9-intel-hda -device hda-duplex,audiodev=hda" % (way.replace("%s", "in"), way.replace("%s", "out")))
    usb = "-audiodev none,id=usb -device qemu-xhci,id=xhci -device usb-audio,id=usbsnd,audiodev=usb,bus=xhci.0"
    none = "-audiodev none,id=n -device ich9-intel-hda -device hda-duplex,audiodev=n"
    vms = [VM("main", "%s %s -vga none -qmp tcp:127.0.0.1:%d,server=on,wait=off" % (hda, usb, qmp_port),
              ["llmos.test_microphone=1"], "llmos-qemu-sound"),
           VM("usual", none + " -vga none", []),
           # Any file that is there counts as the screen's.
           VM("screen", none + " -vga none", ["llmos.test_microphone=1", "llmos.ui_fb=/dev/zero"]),
           VM("stops", none + " -vga none", ["llmos.test_microphone=1"])]
    try:
        others = [Later(lambda: refuses(vms[1], "without the test setting the microphone does not open")),
                  Later(lambda: refuses(vms[2], "with a screen that shows nothing it does not open either")),
                  Later(lambda: microphone_stops(vms[3]))]
        vms[0].ready({"audio.input"})
        main_machine(vms[0], Qmp(qmp_port), OUT + "/speaker.raw")
        for o in others:
            o.get()
    finally:
        for vm in vms:
            vm.stop()
        for f in ("mic.raw", "speaker.raw"):
            if os.path.exists(OUT + "/" + f):
                os.remove(OUT + "/" + f)
    print("%d wrong" % len(bad))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
