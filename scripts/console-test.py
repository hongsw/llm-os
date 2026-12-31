#!/usr/bin/env python3
"""console-test.py [out-dir]

Boots the image the way VirtualBox does (BIOS GRUB ISO from scripts/mkusb.sh
with DATA=auto, a separate NVMe data disk, q35/ICH9, 3 GB, 2 vCPUs, a VGA
framebuffer) and drives the text console through both of its inputs:

  * the PS/2 keyboard (i8042), with the QEMU monitor's `sendkey`;
  * the serial console, by writing to QEMU's stdin.

and takes QEMU monitor screendumps of the 800x600 framebuffer on the way.

Boot 1 (fresh copy of the data disk): language -> "2" on the keyboard (English)
-> "2" (local model) -> time zone -> a question typed on the keyboard -> "안녕하세요" on the serial
console (language follows) -> /setup -> "1" (external API) with URL, API key
and model -> a question to the API. Boot 2 (same disk): straight to the chat,
in English again (what was typed is no choice), with the saved API, a question on the keyboard.

The external API is a second llm-os (built-in 0.5B) booted with an API key,
so the key path is checked end to end; UPSTREAM=stub uses
scripts/stub-upstream.py instead.

Environment: BUILD=build, MODEL_IMG=$BUILD/model.raw, KERNEL (as for mkusb.sh),
UPSTREAM=llmos|stub, UPSTREAM_PORT=18391. Needs KVM, Docker (for mkusb.sh and,
without a host QEMU, scripts/qemu.sh) and Pillow for the PNGs.
"""
import os, re, secrets, shutil, socket, subprocess, sys, threading, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.abspath(os.environ.get("BUILD", os.path.join(ROOT, "build")))
OUT = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(BUILD, "console-test"))
MODEL_IMG = os.environ.get("MODEL_IMG", os.path.join(BUILD, "model.raw"))
UPSTREAM = os.environ.get("UPSTREAM", "llmos")
UPORT = int(os.environ.get("UPSTREAM_PORT", "18391"))
ISO = os.path.join(OUT, "console.iso")
DISK = os.path.join(OUT, "data.raw")
# A throwaway key for the test upstream. It is never printed; the check below
# makes sure the guest does not print it either.
KEY = "sk-test-" + secrets.token_hex(12)

KEYS = {" ": "spc", "\n": "ret", ".": "dot", ",": "comma", "/": "slash", "-": "minus",
        "?": "shift-slash", "!": "shift-1", ":": "shift-semicolon", "'": "apostrophe",
        "+": "shift-equal", "=": "equal", "(": "shift-9", ")": "shift-0"}


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


class Vm:
    def __init__(self, name, args, logfile):
        self.name = name
        self.buf = b""
        self.lock = threading.Lock()
        self.logf = open(logfile, "wb")
        env = dict(os.environ, LLMOS_QEMU_NAME=name)
        self.p = subprocess.Popen([os.path.join(ROOT, "scripts/qemu.sh")] + args, cwd=ROOT, env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        while True:
            b = self.p.stdout.read1(4096)
            if not b:
                return
            with self.lock:
                self.buf += b
            self.logf.write(b)
            self.logf.flush()

    def text(self, start=0):
        with self.lock:
            return self.buf[start:].decode("utf-8", "replace")

    def mark(self):
        with self.lock:
            return len(self.buf)

    def wait(self, pattern, timeout, start=0):
        t0 = time.time()
        while time.time() - t0 < timeout:
            m = re.search(pattern, self.text(start))
            if m:
                return m
            if self.p.poll() is not None:
                break
            time.sleep(0.2)
        tail = self.text(start)[-1500:]
        raise SystemExit(f"[{self.name}] timed out waiting for {pattern!r}; last output:\n{tail}")

    def serial(self, s):
        self.p.stdin.write(s.encode())
        self.p.stdin.flush()

    def stop(self):
        subprocess.run(["docker", "kill", self.name], capture_output=True)
        try:
            self.p.kill()
        except Exception:
            pass
        self.p.wait()


class Monitor:
    def __init__(self, port, timeout=60):
        t0 = time.time()
        while True:
            try:
                self.s = socket.create_connection(("127.0.0.1", port))
                break
            except OSError:
                if time.time() - t0 > timeout:
                    raise
                time.sleep(0.3)
        self._drain()

    def _drain(self):
        self.s.settimeout(0.3)
        out = b""
        try:
            while True:
                b = self.s.recv(4096)
                if not b:
                    break
                out += b
        except socket.timeout:
            pass
        return out

    def cmd(self, c):
        self.s.sendall(c.encode() + b"\n")
        return self._drain()

    def type(self, text):
        for ch in text:
            if ch.isalpha() and ch.isupper():
                k = "shift-" + ch.lower()
            elif ch.isalnum():
                k = ch
            else:
                k = KEYS[ch]
            self.cmd("sendkey " + k)
            time.sleep(0.03)

    def shot(self, name):
        ppm = os.path.join(OUT, name + ".ppm")
        self.cmd("screendump " + ppm)
        time.sleep(0.5)
        try:
            from PIL import Image
            Image.open(ppm).save(os.path.join(OUT, name + ".png"))
            os.remove(ppm)
        except Exception as e:  # keep the PPM
            log("png conversion failed:", e)
        log("screen", name)


def qemu_args(mon, port, disk, extra=()):
    accel = "kvm" if os.access("/dev/kvm", os.W_OK) else "tcg"
    cpu = "host,+x2apic" if accel == "kvm" else "Haswell-v4,+x2apic"
    return ["-machine", f"q35,kernel-irqchip=split,accel={accel}", "-cpu", cpu, "-smp", "2", "-m", "3G",
            "-vga", "std", "-display", "none", "-serial", "stdio", "-no-reboot",
            # TCP, not a unix socket: QEMU may run as root in a container.
            "-monitor", f"tcp:127.0.0.1:{mon},server=on,wait=off",
            "-netdev", f"user,id=n0,hostfwd=tcp:127.0.0.1:{port}-:8080",
            "-device", "virtio-net-pci,netdev=n0,disable-legacy=on,disable-modern=off",
            "-device", "virtio-rng-pci,disable-legacy=on,disable-modern=off",
            "-drive", f"if=none,id=d1,format=raw,file={disk}", "-device", "nvme,drive=d1,serial=llmos0001",
            *extra]


def start_upstream():
    if UPSTREAM == "stub":
        p = subprocess.Popen([sys.executable, os.path.join(ROOT, "scripts/stub-upstream.py"), str(UPORT), "stub"])
        return ("stub", p), "stub"
    disk = os.path.join(OUT, "upstream.raw")
    shutil.copyfile(MODEL_IMG, disk)
    env = dict(os.environ, LLMOS_QEMU_NAME="llmos-console-upstream", MODEL_IMG=disk,
               HTTP_PORT=str(UPORT), MEM="2G", SMP="2")
    logf = open(os.path.join(OUT, "upstream.log"), "wb")
    p = subprocess.Popen(["sh", "-c", 'sleep 100000 | scripts/run.sh "$@"', "_",
                          f"llmos.api_key={KEY}", "llmos.console=off", "llmos.banner=off"],
                         cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=logf, stderr=subprocess.STDOUT)
    t0 = time.time()
    while b"LLMOS model_ready" not in open(os.path.join(OUT, "upstream.log"), "rb").read():
        if time.time() - t0 > 240 or p.poll() is not None:
            raise SystemExit("upstream llm-os did not get ready; see upstream.log")
        time.sleep(1)
    log("upstream llm-os ready on host port", UPORT)
    return ("llmos", p), "qwen2.5-0.5b-instruct"


def stop_upstream(u):
    kind, p = u
    if kind == "llmos":
        subprocess.run(["docker", "kill", "llmos-console-upstream"], capture_output=True)
    p.kill()


def main():
    os.makedirs(OUT, exist_ok=True)
    for f in os.listdir(OUT):
        if f.endswith((".png", ".ppm", ".log", ".sock")):
            os.remove(os.path.join(OUT, f))
    env = dict(os.environ, MODEL="", DATA="auto", TIMEOUT="1", THREADS="2", BUILD=BUILD,
               # Without a key the machine makes one, and its page comes before the first screen.
               API_KEY="console-test",
               # With the Flutter screen in the image the keyboard would be its, not the console's.
               EXTRA=(os.environ.get("EXTRA", "") + " llmos.ui=console").strip())
    subprocess.run([os.path.join(ROOT, "scripts/mkusb.sh"), ISO], env=env, check=True, stdout=subprocess.DEVNULL)
    shutil.copyfile(MODEL_IMG, DISK)

    upstream, umodel = start_upstream()
    url = f"http://10.0.2.2:{UPORT}/v1"
    results = {}
    try:
        # ------------------------------------------------------------ boot 1
        mon = 18394
        vm = Vm("llmos-console-1", qemu_args(mon, 18392, DISK, ["-cdrom", ISO, "-boot", "d"]),
                os.path.join(OUT, "boot1.log"))
        m = Monitor(mon)
        t0 = time.time()
        vm.wait(r"\[init\] init ", 90)
        time.sleep(1.5)
        m.shot("1-boot-screen")
        vm.wait(r"1, 2 \+ Enter", 180)
        results["first_screen_s"] = round(time.time() - t0, 1)
        kb = re.search(r"LLMOS keyboard\s+(.*)", vm.text())
        results["keyboard"] = kb.group(1).strip() if kb else "?"
        m.shot("2-language")
        at = vm.mark()
        m.type("2\n")
        vm.wait(r"Type 1 or 2", 30, at)
        m.shot("2-first-screen")

        # Keyboard: 2 = local model.
        at = vm.mark()
        m.type("2\n")
        # The first choice is followed by the time zone question, once per disk.
        vm.wait(r"Where are you", 60, at)
        m.type("Seoul\n")
        vm.wait(r"The model is ready|Answering with", 300, at)
        vm.wait(r"\n> ", 30, at)
        at = vm.mark()
        m.type("What is a unikernel? Answer in one sentence.\n")
        vm.wait(r"\(\d+ tokens, [\d.]+ tok/s\)", 300, at)
        results["local_reply"] = vm.text(at)
        m.shot("3-chat-local-keyboard")

        # Serial: Korean.
        at = vm.mark()
        vm.serial("안녕하세요\n")
        vm.wait(r"\(\d+ tokens, [\d.]+ tok/s\)", 300, at)
        results["korean_reply"] = vm.text(at)
        m.shot("4-chat-korean-serial")

        # Serial: /setup -> external API.
        at = vm.mark()
        vm.serial("/setup\n")
        vm.wait(r"1 또는 2", 30, at)
        at = vm.mark()
        vm.serial("1\n")
        vm.wait(r"API 주소 \(", 30, at)
        at = vm.mark()
        vm.serial(url + "\n")
        vm.wait(r"API 키 \(", 30, at)
        key_at = vm.mark()
        vm.serial(KEY + "\n")
        # Where conversations will go, without the key; made on a yes only.
        vm.wait(r"내장 엔진 → .*키 있음", 30, key_at)
        vm.serial("y\n")
        vm.wait(r"모델 이름", 60, key_at)
        vm.serial("\n")
        vm.wait(r"대답하는 쪽", 60, key_at)
        m.shot("5-setup-api")
        at = vm.mark()
        m.type("What is the capital of France?\n")
        vm.wait(r"\(\d+ pieces in [\d.]+ s\)", 300, at)
        results["api_reply"] = vm.text(at)
        m.shot("6-chat-api-keyboard")
        results["key_echoed"] = KEY in vm.text(key_at)
        vm.stop()

        # ------------------------------------------------------------ boot 2
        mon = 18395
        vm = Vm("llmos-console-2", qemu_args(mon, 18393, DISK, ["-cdrom", ISO, "-boot", "d"]),
                os.path.join(OUT, "boot2.log"))
        m = Monitor(mon)
        vm.wait(r"Answering with|대답하는 쪽", 180)
        results["second_boot_first_screen"] = bool(re.search(r"Type 1 or 2|1, 2 \+ Enter|대답하는 쪽", vm.text()))
        vm.wait(r"\n> ", 30)
        m.shot("7-second-boot")
        at = vm.mark()
        m.type("Name three colors.\n")
        vm.wait(r"\(\d+ pieces in [\d.]+ s\)", 300, at)
        results["api_reply_2"] = vm.text(at)
        m.shot("8-second-boot-chat")
        results["key_in_logs"] = any(KEY in open(os.path.join(OUT, f), "rb").read().decode("utf-8", "replace")
                                     for f in ("boot1.log", "boot2.log"))
        vm.stop()
    finally:
        for name in ("llmos-console-1", "llmos-console-2"):
            subprocess.run(["docker", "kill", name], capture_output=True)
        stop_upstream(upstream)

    for k, v in results.items():
        v = v if not isinstance(v, str) else re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", v).strip()
        print(f"--- {k}:\n{v}\n")
    ok = (not results["key_echoed"] and not results["key_in_logs"]
          and not results["second_boot_first_screen"])
    print("PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
