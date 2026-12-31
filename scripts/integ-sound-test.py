#!/usr/bin/env python3
"""integ-sound-test.py   (BUILD=build, under a minute with KVM)

#108 + #109 + #114 + #115 together: may an app that the kernel shuts in use the
microphone and the speaker before, while and after it is allowed to? Only
synthetic tones and QEMU's virtual cards; the host's sound is not touched
(builder/qemu-sound.Dockerfile, as scripts/sound-test.py). Needs a BUILD of
  SOUND=1 scripts/build-linux-min.sh $BUILD
  SOUND=1 UI=none APPS=$BUILD/apps BUILD=$BUILD scripts/build.sh initramfs
REPEATS=10. Exits 1 when something is wrong.
"""
import importlib.util, json, os, shutil, subprocess, sys, threading, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("sound_test", ROOT + "/scripts/sound-test.py")
st = importlib.util.module_from_spec(spec)
spec.loader.exec_module(st)
check, Later, BUILD, ADMIN, REPEATS = st.check, st.Later, st.BUILD, st.ADMIN, st.REPEATS
OUT = st.OUT = BUILD + "/integ-sound-test"
SPEAKER = OUT + "/speaker.raw"
CARD = ("-audiodev alsa,id=hda,in.dev=mic,out.dev=speaker,%s,%s,timer-period=2000,out.buffer-length=20000,out.period-length=5000"
        " -device ich9-intel-hda -device hda-duplex,audiodev=hda -vga none"
        % tuple("X.frequency=48000,X.channels=2,X.format=s16,X.try-poll=off".replace("X", w) for w in ("in", "out")))
NONE = "-audiodev none,id=n -device ich9-intel-hda -device hda-duplex,audiodev=n -vga none"
ISOLATED = {"level": "isolated", "enforced": ["user", "files", "processes", "network", "limits", "syscalls"]}


class VM(st.VM):
    def __init__(self, name, raw, sound, cmdline, image):
        self.port, self.name = st.free_port(), "llmos-integ-%d-%s" % (os.getpid(), name)
        env = dict(os.environ, BUILD=BUILD, KERNEL="linux-min-sound", MODEL_IMG=raw, HTTP_PORT=str(self.port), MEM="1G",
                   LLMOS_QEMU_NAME=self.name, QEMU_SOUND=sound, SOUND_TEST=OUT, LLMOS_QEMU_DOCKER="1", LLMOS_QEMU_IMAGE=image, API_KEY=st.KEY)
        self.log = open("%s/%s.log" % (OUT, name), "wb")
        self.p = subprocess.Popen([ROOT + "/scripts/run.sh", "llmos.admin_token=" + ADMIN, *cmdline], env=env, cwd=ROOT,
                                  stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)

    def up(self):
        end = time.time() + 60
        while time.time() < end and self.p.poll() is None:
            try:
                apps = {a["id"]: a for a in self.call("GET", "/v1/llmos/apps")[1]["data"]}
                kinds = {d["kind"] for d in self.call("GET", "/v1/llmos/devices")[1]["data"]}
                if all(apps[i]["state"] == "running" for i in ("iso", "other")) and len(kinds) == 2 and self.do("state"):
                    return apps
            except (OSError, st.http.client.HTTPException, ValueError, KeyError):
                pass
            time.sleep(0.2)
        sys.exit("%s did not get ready: see %s" % (self.name, self.log.name))

    def do(self, path, app="iso"):
        s, b = self.call("GET", "/apps/%s/%s" % (app, path))
        assert s == 200, (path, s, b)
        return b

    def allow(self, kind, granted=True, app="iso"):
        s, b = self.call("POST", "/v1/llmos/devices/grants", {"app": app, "permission": "audio." + kind, "granted": granted}, True)
        assert (s, b["granted"]) == (200, granted), (s, b)


def code(b):
    a = b.get("why") or b.get("answer") or {}
    return b["status"], (a.get("error") or {}).get("code")


def heard_since(vm, a):
    """Bytes of sound that reached the app in the 0.25 s after the state `a`."""
    time.sleep(0.25)
    return vm.do("state")["heard"] - a["heard"]


def main_vm(raw):
    vm = VM("main", raw, CARD, ["llmos.test_microphone=1"], "llmos-qemu-sound")
    try:
        apps = vm.up()
        check(apps["iso"]["isolation"] == ISOLATED and apps["other"]["isolation"] == ISOLATED, "both apps are isolated: %s" % apps["iso"]["isolation"])

        # 1. Before.
        check(code(vm.do("listen?ms=300")) == (403, "device_not_granted"), "before: the microphone is refused")
        at = st.size(SPEAKER)
        check(code(vm.do("play?ms=300")) == (403, "device_not_granted"), "before: the speaker is refused")
        time.sleep(0.2)
        check(vm.do("state")["heard"] == 0 and not any(st.samples(SPEAKER, at)), "before: no sound reached the app or the card")
        t = vm.do("tries")
        print("        " + json.dumps(t))
        check("OPEN" not in t["files"].values() and t["tcp_8081"] != "OPEN", "the app reaches no sound file, no machine socket and no TCP port")
        h = {k: v[0] for k, v in t["http"].items()}
        check(h == {"no_token_list": 401, "no_token_listen": 401, "wrong_token_listen": 401, "allow_itself": 403, "take_from_other": 403,
                    "setup": 403, "home": 403, "status": 200}, "API: %s" % t["http"])

        # 2. Allowed.
        vm.allow("input")
        check(code(vm.do("play?ms=100")) == (403, "device_not_granted"), "the microphone alone does not open the speaker")
        vm.allow("output")
        for _ in range(3):  # QEMU's ALSA microphone is silent once in about 20 times (sound-test.py)
            b = vm.do("listen?ms=1000")
            if b["samples"] > 8000:
                break
        check(b["status"] == 200 and abs(b["hz"] - st.MIC_HZ) < 15 and b["rms"] > 1000, "allowed: hears the tone of %d Hz: %s" % (st.MIC_HZ, b))
        at = st.size(SPEAKER)
        b = vm.do("play?ms=1000&hz=440")
        time.sleep(0.2)
        got = st.tone(st.samples(SPEAKER, at))
        check(b["status"] == 200 and b["answer"]["played_ms"] == 1000 and abs(got[0] - 440) < 15 and abs(got[2] - 1) < 0.05, "allowed: plays: %s, on the card %d Hz, %.2f s" % (b, got[0], got[2]))
        use = Later(lambda: vm.do("listen?ms=1200"))
        time.sleep(0.4)
        check(code(vm.do("listen?ms=100", "other")) == (403, "device_not_granted"), "the other isolated app is still refused")
        check(vm.do("stop?input", "other")["status"] == 403, "and cannot stop this one")
        check(use.get()["ended"] == "time", "which goes on")

        # 3. Taken back while in use.
        cut, after, late, again, storm = [], [], [], 0, 0
        for _ in range(REPEATS):
            use = Later(lambda: vm.do("listen?ms=5000"))
            time.sleep(0.4)
            t0 = time.monotonic()
            vm.allow("input", False)
            cut.append((time.monotonic() - t0) * 1000)
            state = vm.do("state")  # the answer has come
            tries = [Later(lambda: vm.do("listen?ms=200")) for _ in range(4)]  # at once
            after.append(heard_since(vm, state))
            storm += sum(code(x.get()) != (403, "device_not_granted") for x in tries)
            b = use.get()
            again += b["old_connection"] != "closed"
            late.append((state["now"] - b["last"]) / 1000)  # on the app's clock
            assert b["ended"] == "stopped" and b["samples"] > 0, b
            vm.allow("input")
        st.report("microphone, taken back in use: until the answer, on the host", cut)
        check(not any(after), "microphone: bytes of sound that reached the app after the answer: %s; its last sound was %.1f to %.1f ms before the first look after it" % (after, min(late), max(late)))
        check(storm == 0, "microphone: opened again at once: %d of %d refused" % (4 * REPEATS - storm, 4 * REPEATS))
        check(again == 0, "microphone: the old connection is closed and takes no new request")
        check(heard_since(vm, vm.do("state")) == 0 and vm.do("state")["streams"] == 0, "allowed again: nothing starts by itself")
        check(vm.do("listen?ms=300")["status"] == 200, "allowed again: a new request works")

        silent, again = [], 0
        for _ in range(REPEATS):
            end = threading.Event()
            use = Later(lambda: vm.do("play?ms=5000&hz=440"))
            time.sleep(0.4)
            seen = Later(lambda: st.last_sound(SPEAKER, end))
            time.sleep(0.05)
            t0 = time.monotonic()
            vm.allow("output", False)
            again += code(vm.do("play?ms=200")) != (403, "device_not_granted")
            b = use.get()
            time.sleep(0.15)
            end.set()
            silent.append((seen.get() - t0) * 1000)
            assert b["status"] == 200 and b["answer"]["stopped"] == "revoked" and silent[-1] > 0, (b, silent)
            vm.allow("output")
        st.report("speaker, taken back in use: until the last sound out of the card", silent)
        check(again == 0, "speaker: opened again: %d of %d refused" % (REPEATS - again, REPEATS))

        # One permission does not take the other with it.
        speak, use = Later(lambda: vm.do("play?ms=1200&hz=440")), Later(lambda: vm.do("listen?ms=5000"))
        time.sleep(0.4)
        vm.allow("input", False)
        check(use.get()["ended"] == "stopped" and speak.get()["answer"] == {"played_ms": 1200, "stopped": None}, "taking the microphone leaves the speaker playing")
        vm.allow("input")
        # The app gives it up itself.
        use = Later(lambda: vm.do("listen?ms=5000"))
        time.sleep(0.4)
        d = vm.do("drop?input")
        check(d["status"] == 200 and use.get()["ended"] == "stopped" and code(vm.do("listen?ms=100")) == (403, "device_not_granted"), "the app may give its own permission up, and is then refused")
        check(code(vm.do("play?ms=100"))[0] == 200, "the speaker is still allowed")
    finally:
        vm.stop()  # the power is cut

    vm = VM("again", raw, NONE, ["llmos.test_microphone=1"], "llmos-qemu")
    try:
        vm.up()
        check(code(vm.do("listen?ms=100")) == (403, "device_not_granted"), "after a power cut: what was taken back stays so")
        check(code(vm.do("play?ms=100"))[0] == 200, "after a power cut: what was allowed stays so")
        audit = [e["device_grant"] for e in vm.call("GET", "/v1/llmos/audit")[1]["data"] if e.get("change") == "device_grant"]
        print("        last audit entries: " + json.dumps(audit[-3:]))
        check(audit[-1]["event"] == "revoked" and audit[-1]["permission"] == "audio.input", "the audit log ends with the revoke")
    finally:
        vm.stop()


def usual_vm(raw):
    vm = VM("usual", raw, NONE, [], "llmos-qemu")
    try:
        vm.up()
        vm.allow("input")
        check(code(vm.do("listen?ms=100")) == (403, "indicator_unavailable"), "without llmos.test_microphone=1 an allowed isolated app gets no microphone")
    finally:
        vm.stop()


def volume(name):
    src, raw = "%s/%s-volume" % (OUT, name), "%s/%s.raw" % (OUT, name)
    for app in ("iso", "other"):
        os.makedirs("%s/apps/%s/bin" % (src, app))
        shutil.copy(OUT + "/iso", "%s/apps/%s/bin/iso" % (src, app))
        with open("%s/apps/%s/llmos-app.json" % (src, app), "w") as f:
            json.dump({"llmos_app": 1, "id": app, "name": app, "kind": "exec", "exec": {"path": "bin/iso"}, "expose": True,
                       "permissions": ["audio.input", "audio.output"]}, f)
    subprocess.run([ROOT + "/scripts/mkconfig-volume.sh", src, raw], check=True, stdout=subprocess.DEVNULL)
    return raw


def main():
    shutil.rmtree(OUT, ignore_errors=True)
    os.makedirs(OUT)
    second = st.array.array("h")
    for i in range(48000):
        second.extend([round(8000 * st.math.sin(2 * st.math.pi * st.MIC_HZ * i / 48000))] * 2)
    with open(OUT + "/mic.raw", "wb") as f:
        f.write(second.tobytes() * 10)
    open(SPEAKER, "wb").close()
    subprocess.run(["docker", "run", "--rm", "-u", "%d:%d" % (os.getuid(), os.getgid()), "-v", ROOT + ":" + ROOT, "llmos-otp-cross", "clang",
                    "--target=x86_64-alpine-linux-musl", "--sysroot=/sysroot", "-fuse-ld=lld", "-O2", "-static", "-s", "-Wall",
                    "-o", OUT + "/iso", ROOT + "/tools/integ-sound/iso.c", "-lm"], check=True)
    subprocess.run(["docker", "build", "-q", "-t", "llmos-qemu-sound", "-f", ROOT + "/builder/qemu-sound.Dockerfile", ROOT + "/builder"], check=True, stdout=subprocess.DEVNULL)
    a, b = volume("main"), volume("usual")
    try:
        usual = Later(lambda: usual_vm(b))
        main_vm(a)
        usual.get()
    finally:
        for f in ("mic.raw", "speaker.raw"):
            os.remove(OUT + "/" + f)
    print("%d wrong" % len(st.bad))
    sys.exit(1 if st.bad else 0)


if __name__ == "__main__":
    main()
