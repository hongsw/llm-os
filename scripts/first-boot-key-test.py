#!/usr/bin/env python3
"""first-boot-key-test.py [out-dir] [scenario ...]

The checks of docs/first-boot-key.ko.md 8절 on the real image: a machine that
makes its own API key (the default) shows it on its screen and
nowhere else. Boots scripts/mkusb.sh images in QEMU the way a PC boots a
USB stick, types on the PS/2 keyboard and the serial console, reads the
text console off screendumps of the framebuffer (the kernel's 8x8 font), and
looks for the key in everything the serial port said.

Scenarios (default: all, WORKERS at a time):

  bios, uefi   no data disk: the key on the screen, not on the serial port;
               every /v1 request refused until the key is known; /key and
               /key new, from the keyboard and from the serial console
  disk         kept with mode 0600; /key new, then the power is cut at once:
               the next boot has the new key and does not show it by itself
  full         a data disk with no room: a key in memory
  busy         the serial console prints and scrolls all the time: the key's page
               keeps coming back
  hwrng        a CPU without RDRAND, with virtio-rng: a key
  norandom     neither: no key, 401 api_key_unavailable, and the screen says why
  headless     no framebuffer: the key goes nowhere, not to the serial port
  given        an image with API_KEY=: that key, nothing shown
  open         an image with NO_KEY=1 (llmos.api_key_auto=0): no key asked for,
               and it says so
  default      nothing about making a key on the command line: as with =1
  flutter      the Flutter screen shows it (compare flutter-*.png by eye with
               flutter.key, which is read from the data disk)
  flutter-norandom   the Flutter screen says why there is none

The images themselves: mkusb.sh warns for NO_KEY=1 only, and makes none when
it is given API_KEY= as well.

The keys belong to machines that are gone when the test ends.

Environment: BUILD=build, KERNEL and INITRAMFS as for mkusb.sh, WORKERS=3,
PORT=18610 (two host ports a scenario from here), NAME=llmos-fbkey (QEMU
container names). Needs Docker, mke2fs and debugfs;
uses KVM when /dev/kvm is writable (a scenario is then under a minute).
"""
import concurrent.futures, os, re, shutil, socket, subprocess, sys, threading, time, traceback
import urllib.error, urllib.request, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.abspath(os.environ.get("BUILD", os.path.join(ROOT, "build")))
OUT = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(BUILD, "first-boot-key-test"))
PORT = int(os.environ.get("PORT", "18610"))
NAME = os.environ.get("NAME", "llmos-fbkey")
GIVEN = "given-to-the-image-0001"
KEY = r"[a-km-np-z2-9]{4}(?:-[a-km-np-z2-9]{4}){3}"
# As scripts/console-test.py: without access to /dev/kvm the emulated CPU,
# which has RDRAND too unless it is taken away. Slower, the same checks.
KVM = os.access("/dev/kvm", os.R_OK | os.W_OK)
CPU = "host,+x2apic" if KVM else "Haswell-v4,+x2apic,+rdrand"
SLOW = 1 if KVM else 4
TEXT = "llmos.ui=console"

# '!'..'~' of font8x8's BASIC_LEGACY (public domain), eight rows a letter,
# the lowest bit leftmost: what the kernel draws text with.
FONT = bytes.fromhex(
    "183c3c1818001800363600000000000036367f367f3636000c3e031e301f0c00006333180c6663001c361c6e3b336e00"
    "0606030000000000180c0606060c1800060c1818180c060000663cff3c660000000c0c3f0c0c000000000000000c0c06"
    "0000003f0000000000000000000c0c006030180c060301003e63737b6f673e000c0e0c0c0c0c3f001e33301c06333f00"
    "1e33301c30331e00383c36337f3078003f031f3030331e001c06031f33331e003f3330180c0c0c001e33331e33331e00"
    "1e33333e30180e00000c0c00000c0c00000c0c00000c0c06180c0603060c180000003f00003f0000060c1830180c0600"
    "1e3330180c000c003e637b7b7b031e000c1e33333f3333003f66663e66663f003c66030303663c001f36666666361f00"
    "7f46161e16467f007f46161e16060f003c66030373667c003333333f333333001e0c0c0c0c0c1e007830303033331e00"
    "6766361e366667000f06060646667f0063777f7f6b63630063676f7b736363001c36636363361c003f66663e06060f00"
    "1e3333333b1e38003f66663e366667001e33070e38331e003f2d0c0c0c0c1e003333333333333f0033333333331e0c00"
    "6363636b7f7763006363361c1c3663003333331e0c0c1e007f6331184c667f001e06060606061e0003060c1830604000"
    "1e18181818181e00081c36630000000000000000000000ff0c0c18000000000000001e303e336e000706063e66663b00"
    "00001e3303331e003830303e33336e0000001e333f031e001c36060f06060f0000006e33333e301f0706366e66666700"
    "0c000e0c0c0c1e00300030303033331e070666361e3667000e0c0c0c0c0c1e000000337f7f6b630000001f3333333300"
    "00001e3333331e0000003b66663e060f00006e33333e307800003b6e66060f0000003e031e301f00080c3e0c0c2c1800"
    "0000333333336e0000003333331e0c000000636b7f7f3600000063361c36630000003333333e301f00003f190c263f00"
    "380c0c070c0c38001818180018181800070c0c380c0c07006e3b000000000000"
)
GLYPHS = {FONT[i * 8:i * 8 + 8]: chr(33 + i) for i in range(94)}
GLYPHS[bytes(8)] = " "
KEYS = {" ": "spc", "\n": "ret", "/": "slash", "-": "minus", ".": "dot"}


def png(path, w, h, rgb):
    def chunk(kind, data):
        return len(data).to_bytes(4, "big") + kind + data + zlib.crc32(kind + data).to_bytes(4, "big")
    rows = b"".join(b"\0" + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", w.to_bytes(4, "big") + h.to_bytes(4, "big") + b"\x08\x02\0\0\0")
                + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


class Failed(Exception):
    pass


def check(ok, what):
    if not ok:
        raise Failed(what)


class Vm:
    def __init__(self, scenario, n, iso, port, disk=None, uefi=False, cpu=CPU, rng=True, vga="std"):
        self.tag, self.port = f"{scenario}-{n}", port
        self.name = f"{NAME}-{scenario}-{n}"
        self.buf, self.lock = b"", threading.Lock()
        self.log = open(os.path.join(OUT, self.tag + ".serial.log"), "wb")
        self.codes = []  # (status or "refused", error.code) of /v1 before the key is used
        args = ["-machine", "q35,kernel-irqchip=split,accel=" + ("kvm" if KVM else "tcg"), "-cpu", cpu, "-smp", "2", "-m", "3G",
                "-vga", vga, "-display", "none", "-serial", "stdio", "-no-reboot",
                "-monitor", f"tcp:127.0.0.1:{port + 1},server=on,wait=off",
                "-device", "qemu-xhci,id=xhci",
                "-drive", f"if=none,id=stick,format=raw,readonly=on,file={iso}",
                "-device", "usb-storage,bus=xhci.0,drive=stick,bootindex=0",
                "-netdev", f"user,id=n0,hostfwd=tcp:127.0.0.1:{port}-:8080",
                "-device", "virtio-net-pci,netdev=n0,disable-legacy=on,disable-modern=off,romfile="]
        if rng:
            args += ["-device", "virtio-rng-pci,disable-legacy=on,disable-modern=off"]
        if disk:
            args += ["-drive", f"if=none,id=d1,format=raw,cache=writethrough,file={disk}",
                     "-device", "nvme,drive=d1,serial=llmos0001"]
        if uefi:
            fw = "/usr/share/OVMF/OVMF_"
            args = ["-drive", f"if=pflash,format=raw,readonly=on,file={fw}CODE_4M.fd",
                    "-drive", f"if=pflash,format=raw,snapshot=on,file={fw}VARS_4M.fd"] + args
        env = dict(os.environ, LLMOS_QEMU_NAME=self.name, LLMOS_QEMU_DOCKER="1")
        self.t0 = time.time()
        self.p = subprocess.Popen([os.path.join(ROOT, "scripts/qemu.sh")] + args, cwd=OUT, env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        threading.Thread(target=self._read, daemon=True).start()
        self.polling = True
        threading.Thread(target=self._poll, daemon=True).start()
        self.mon = None

    def _read(self):
        while b := self.p.stdout.read1(4096):
            with self.lock:
                self.buf += b
            self.log.write(b)
            self.log.flush()

    # What a stranger on the network gets from the first moment on.
    def _poll(self):
        while self.polling and self.p.poll() is None:
            self.codes.append(self.get("/v1/models"))
            time.sleep(0.02)

    def text(self, start=0):
        with self.lock:
            return self.buf[start:].decode("utf-8", "replace").replace("\r", "")

    def mark(self):
        with self.lock:
            return len(self.buf)

    def wait(self, pattern, timeout=60, start=0):
        end = time.time() + timeout * SLOW
        while time.time() < end and self.p.poll() is None:
            if m := re.search(pattern, self.text(start)):
                return m
            time.sleep(0.05)
        raise Failed(f"no {pattern!r} on the serial console; last: {self.text(start)[-600:]!r}")

    def get(self, path, key=None):
        r = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}")
        if key:
            r.add_header("authorization", "Bearer " + key)
        try:
            with urllib.request.urlopen(r, timeout=3) as a:
                a.read()
                return a.status, None
        except urllib.error.HTTPError as e:
            m = re.search(rb'"code":"(\w+)"', e.read())
            return e.code, m and m[1].decode()
        except OSError:
            return "refused", None

    def cmd(self, c):
        if not self.mon:
            end = time.time() + 20
            while True:
                try:
                    self.mon = socket.create_connection(("127.0.0.1", self.port + 1))
                    break
                except OSError:
                    if time.time() > end:
                        raise
                    time.sleep(0.2)
            self.mon.settimeout(5)
            self._answer()
        self.mon.sendall(c.encode() + b"\n")
        self._answer()

    def _answer(self):
        b = b""
        while not b.endswith(b"(qemu) "):
            b += self.mon.recv(4096)

    def type(self, text):
        for ch in text:
            self.cmd("sendkey " + KEYS.get(ch, ch))
            time.sleep(0.12)

    def serial(self, text):
        self.p.stdin.write(text.encode())
        self.p.stdin.flush()

    # A screendump: width, height and RGB bytes; saved as a PNG under `name`.
    def shot(self, name=None):
        ppm = os.path.join(OUT, self.tag + ".ppm")
        self.cmd("screendump " + ppm)
        end = time.time() + 5
        while True:
            try:
                magic, size, _, rgb = open(ppm, "rb").read().split(b"\n", 3)
                w, h = map(int, size.split())
                if magic == b"P6" and len(rgb) == w * h * 3:
                    break
            except (OSError, ValueError):
                pass
            if time.time() > end:
                raise Failed("no screendump")
            time.sleep(0.05)
        if name:
            png(os.path.join(OUT, f"{self.tag}-{name}.png"), w, h, rgb)
        return w, h, rgb

    # The text console, read letter by letter; DEL for what is no letter.
    def screen(self, name=None):
        w, h, rgb = self.shot(name)
        lit = bytes(v > 100 for v in rgb[::3])
        lines = []
        for y in range(0, h - 7, 8):
            line = ""
            for x in range(0, w - 7, 8):
                rows = [lit[(y + r) * w + x:(y + r) * w + x + 8] for r in range(8)]
                line += GLYPHS.get(bytes(sum(1 << i for i in range(8) if row[i]) for row in rows), "\x7f")
            lines.append(line.rstrip())
        return "\n".join(lines)

    def on_screen(self, pattern, name=None, timeout=15):
        end = time.time() + timeout * SLOW
        while True:
            s = self.screen()
            if m := re.search(pattern, s):
                if name:
                    self.shot(name)
                return m
            if time.time() > end:
                self.shot((name or "x") + "-missing")
                raise Failed(f"no {pattern!r} on the screen:\n{s}")
            time.sleep(0.2)

    def key_shown(self, name):
        key = self.on_screen(r"(?m)^ {10}(" + KEY + r")$", name)[1]
        check("API KEY OF THIS MACHINE" in self.screen(), "the page has its title")
        return key

    def stop(self):
        self.polling = False
        subprocess.run(["docker", "kill", self.name], capture_output=True)
        self.p.wait()
        time.sleep(0.2)
        self.log.close()

    # Not the key, nor a part of it, in any case.
    def silent(self, *keys):
        said = self.text().lower()
        for k in keys:
            for part in [k, k.replace("-", "")] + k.split("-"):
                check(part not in said, f"{self.tag}: the serial port said a key or a part of it")

    def shut_until(self, key, code=None):
        end = time.time() + 20
        while time.time() < end and not any(s != "refused" for s, _ in self.codes):
            time.sleep(0.1)
        self.polling = False
        seen = set(self.codes)
        check(seen <= {("refused", None), (401, code)}, f"before the key was used: {seen}")
        check((401, code) in seen, "the port was open and refused")
        check(self.get("/v1/models") == (401, code), "no key: 401")
        check(self.get("/v1/models", "aaaa-aaaa-aaaa-aaaa") == (401, code), "a wrong key: 401")
        check(self.get("/healthz")[0] == 200, "/healthz stays open")
        if key:
            check(self.get("/v1/llmos/tools", key)[0] == 200, "the key read off the screen opens the API")


def iso(name, **env):
    d = os.path.join(OUT, "iso-" + name)
    e = {k: v for k, v in os.environ.items() if k not in ("API_KEY", "NO_KEY", "EXTRA")}
    e.update(BUILD=BUILD, MODEL="", TIMEOUT="0", UPSTREAM="http://10.0.2.2:9/v1", **env)
    r = subprocess.run([os.path.join(ROOT, "scripts/mkusb.sh"), os.path.join(d, "usb.iso")], env=e,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if r.returncode:
        raise SystemExit(f"mkusb.sh {name}: {r.stdout.decode()}")
    if (b"WARNING: NO_KEY=1" in r.stdout) != ("NO_KEY" in env):
        raise SystemExit(f"mkusb.sh {name}: a warning for NO_KEY=1, and only then: {r.stdout.decode()}")
    return os.path.join(d, "usb.iso")


ISOS = {
    "auto": dict(EXTRA=TEXT),
    "auto-busy": dict(EXTRA=f"{TEXT} llmos.memlog=500"),
    "auto-data": dict(EXTRA=TEXT, DATA="auto"),
    "auto-flutter": dict(),
    "auto-flutter-data": dict(DATA="auto"),
    "given": dict(EXTRA=TEXT, API_KEY=GIVEN),
    "open": dict(EXTRA=TEXT, NO_KEY="1"),
    # Any llmos.api_key* word keeps mkusb.sh from adding llmos.api_key_auto=1.
    "default": dict(EXTRA=f"llmos.api_key_show=0 {TEXT}"),
}
MADE = {}


def refuses_both():
    both = os.path.join(OUT, "both.iso")
    r = subprocess.run([os.path.join(ROOT, "scripts/mkusb.sh"), both], capture_output=True,
                       env=dict(os.environ, BUILD=BUILD, MODEL="", API_KEY=GIVEN, NO_KEY="1"))
    if r.returncode == 0 or os.path.exists(both) or b"both set" not in r.stderr:
        raise SystemExit("mkusb.sh made an image with API_KEY= and NO_KEY=1")


def disk(name, mb=32):
    p = os.path.join(OUT, name + ".raw")
    if os.path.exists(p):
        os.remove(p)
    subprocess.run(["truncate", "-s", f"{mb}M", p], check=True)
    subprocess.run(["mke2fs", "-q", "-F", "-t", "ext2", "-b", "4096", "-L", "llmos-models",
                    "-O", "^dir_index,^resize_inode,^ext_attr", p], check=True)
    return p


def debugfs(p, *cmds, write=False):
    out = b""
    for c in cmds:
        out += subprocess.run(["debugfs"] + (["-w"] if write else []) + ["-R", c, p], capture_output=True).stdout
    return out.decode()


def disk_key(p):
    return debugfs(p, "cat /llmos/api_key").strip()


ASKED = r"1, 2 \+ Enter"  # the language, the first question after the key's page
NEXT = ASKED + r"|Where are you\?|Type 1 or 2"


def to_chat(vm):
    """Enter on the key's page, then English and the time zone, to the chat."""
    at = vm.mark()
    vm.type("\n")
    vm.wait(ASKED, start=at)
    at = vm.mark()
    vm.type("2\n")
    vm.wait(NEXT, start=at)
    at = vm.mark()
    vm.type("\n")
    vm.wait(r"/key new[^\n]*\n\n> ", start=at)


def memory(name, port, uefi=False, image="auto"):
    vm = Vm(name, 1, MADE[image], port, uefi=uefi)
    try:
        vm.wait(r"LLMOS api_key +made at boot  kept=memory  \(shown on the screen only\)")
        vm.wait(r"on its screen\. Press Enter")
        key = vm.key_shown("1-key")
        check("changes when the machine is switched off" in vm.screen(), "says that it changes")
        # Something else writes to the console: the page has to survive it.
        vm.serial("x" * 8)
        time.sleep(3 * SLOW)
        check(vm.key_shown("2-key-later") == key, "still there, whole")
        vm.shut_until(key)
        to_chat(vm)
        check(key not in vm.screen("3-after-enter"), "gone from the screen after Enter")

        at = vm.mark()
        vm.serial("/key\n")  # asked for on the serial port: still only the screen
        vm.wait(r"on its screen", start=at)
        check(vm.key_shown("4-key-again") == key, "/key shows the same")
        vm.serial("\n")
        time.sleep(1 * SLOW)
        at = vm.mark()
        vm.type("/key new\n")
        vm.wait(r"Type y", start=at)
        vm.type("y\n")
        vm.wait(r"on its screen", start=at)
        new = vm.key_shown("5-new-key")
        check(new != key, "/key new makes another")
        check(vm.get("/v1/llmos/tools", key)[0] == 401, "the old key is refused")
        check(vm.get("/v1/llmos/tools", new)[0] == 200, "the new key works")
        vm.silent(key, new)
        return ""
    finally:
        vm.stop()


def s_bios(port): return memory("bios", port)
def s_uefi(port): return memory("uefi", port, uefi=True)
def s_default(port): return memory("default", port, image="default")


def s_disk(port):
    d = disk("disk")
    vm = Vm("disk", 1, MADE["auto-data"], port, d)
    try:
        vm.wait(r"LLMOS api_key +made at boot  kept=disk")
        first = vm.key_shown("1-key")
        check("stays the same after a restart" in vm.screen(), "says that it is kept")
        vm.shut_until(first)
        # The console asks for a backend too here: the API, never answered.
        at = vm.mark()
        vm.type("\n")
        vm.wait(ASKED, start=at)
        for line, then in [("2", r"Type 1 or 2"), ("1", r"API base URL"), ("http://10.0.2.2:9/v1", r"API key \("), ("", r"Type y"),
                           ("y", r"Model name"), ("m", r"Where are you"), ("", r"/key new[^\n]*\n\n> ")]:
            at = vm.mark()
            vm.serial(line + "\n")
            vm.wait(then, start=at)
        at = vm.mark()
        vm.type("/key new\n")
        vm.wait(r"Type y", start=at)
        vm.type("y\n")
        vm.wait(r"on its screen", start=at)
        second = vm.key_shown("2-new-key")
        vm.silent(first, second)
    finally:
        vm.stop()  # SIGKILL: the power is cut
    check(second != first, "/key new makes another")
    check(disk_key(d) == second, "the new key is on the disk")
    check(re.search(r"Mode:\s+0600", debugfs(d, "stat /llmos/api_key")), "with mode 0600")
    audit = debugfs(d, "cat /llmos/state/audit.jsonl")
    check(re.findall(r'"event":"(\w+)"', audit) == ["created", "replaced"], "audit: created, replaced")
    check(first not in audit and second not in audit, "no key in the audit log")

    vm = Vm("disk", 2, MADE["auto-data"], port, d)
    try:
        vm.wait(r"LLMOS api_key +read from the disk")
        vm.wait(r"/key new[^\n]*\n\n> ")
        check(not re.search(KEY, vm.screen("3-second-boot")), "not shown by itself")
        vm.shut_until(second)
        check(vm.get("/v1/llmos/tools", first)[0] == 401, "the key before /key new is refused")
        vm.type("/key\n")
        check(vm.key_shown("4-second-boot-key") == second, "/key shows it")
        vm.silent(first, second)
    finally:
        vm.stop()
    return ""


def s_full(port):
    d = disk("full", 8)
    big = os.path.join(OUT, "full.fill")
    free = int(re.search(r"Free blocks:\s+(\d+)", debugfs(d, "show_super_stats -h"))[1])
    # What is left takes the state directory and the audit log, not the key.
    with open(big, "wb") as f:
        f.write(b"x" * 4096 * (free - 6))
    debugfs(d, "mkdir llmos", f"write {big} fill", write=True)
    os.remove(big)
    vm = Vm("full", 1, MADE["auto-data"], port, d)
    try:
        line = vm.wait(r"LLMOS api_key +made at boot[^\n]*")[0]
        key = vm.key_shown("1-key")
        vm.shut_until(key)
        vm.silent(key)
    finally:
        vm.stop()
    check("kept=memory" in line and "not_on_disk=" in line, line)
    check(disk_key(d) == "", "no key on the disk")
    return line.strip()


def s_busy(port):
    vm = Vm("busy", 1, MADE["auto-busy"], port)
    try:
        key = vm.key_shown("1-key")
        # Until the copy of the serial console has filled the screen and scrolls.
        # A line of llmos.memlog takes three of the screen's 75 rows.
        end = time.time() + 40 * SLOW
        while (n := vm.text().count("LLMOS mem ")) < 35:
            check(time.time() < end, f"the serial console scrolls ({n} lines)")
            time.sleep(0.2)
        t0, last, gone, seen, looks = time.time(), time.time(), 0.0, 0, 0
        while time.time() < t0 + 12:
            looks += 1
            if key in vm.screen():
                last, seen = time.time(), seen + 1
            gone = max(gone, time.time() - last)
        vm.key_shown("2-key-scrolled")
        check(gone < 1 * SLOW, f"the key was off the screen for {gone:.1f} s")
        vm.silent(key)
    finally:
        vm.stop()
    return f"key there in {seen} of {looks} looks, away for {gone:.1f} s at most"


def s_hwrng(port):
    vm = Vm("hwrng", 1, MADE["auto"], port, cpu=CPU.replace(",+rdrand", "") + ",-rdrand")
    try:
        vm.wait(r"LLMOS api_key +made at boot")
        key = vm.key_shown("1-key")
        vm.shut_until(key)
        vm.silent(key)
    finally:
        vm.stop()
    return ""


def s_norandom(port):
    vm = Vm("norandom", 1, MADE["auto"], port, cpu=CPU.replace(",+rdrand", "") + ",-rdrand", rng=False)
    try:
        vm.wait(r"LLMOS api_key +NONE  reason=no_randomness")
        vm.on_screen(r"THIS MACHINE HAS NO API KEY", "1-page")
        vm.shut_until(None, "api_key_unavailable")
        to_chat(vm)
        check(vm.get("/v1/llmos/status")[0] == 401, "still shut")
    finally:
        vm.stop()
    return ""


def s_headless(port):
    vm = Vm("headless", 1, MADE["auto-data"], port, d := disk("headless"), vga="none")
    try:
        vm.wait(r"LLMOS api_key +made at boot  kept=disk[^\n]*\n?[^\n]*NO SCREEN")
        vm.wait(ASKED)
        time.sleep(1 * SLOW)
        key = disk_key(d)
        check(re.fullmatch(KEY, key), "a key on the disk")
        vm.shut_until(key)
        vm.silent(key)
    finally:
        vm.stop()
    return ""


def s_given(port):
    vm = Vm("given", 1, MADE["given"], port)
    try:
        vm.wait(NEXT)
        vm.shut_until(GIVEN)
        check(re.search(r"LLMOS api_key +set by the kernel command line", vm.text()), "says where the key is from")
        check("API KEY OF" not in vm.screen("1-first-screen"), "nothing shown")
    finally:
        vm.stop()
    return ""


def s_open(port):
    vm = Vm("open", 1, MADE["open"], port)
    try:
        vm.wait(NEXT)
        check(vm.get("/v1/llmos/tools")[0] == 200, "open")
        check(re.search(r"LLMOS api_key +NONE", vm.text()), "says that it is open")
    finally:
        vm.stop()
    return ""


def s_flutter(port):
    d = disk("flutter")
    vm = Vm("flutter", 1, MADE["auto-flutter-data"], port, d)
    try:
        vm.wait(r"\] first frame ")
        time.sleep(4 * SLOW)
        first = disk_key(d)
        vm.shot("1-key")  # in both languages: none is chosen yet
        vm.shut_until(first)
        vm.type("\n")
        time.sleep(1 * SLOW)
        vm.shot("2-after-enter")  # the language
        vm.type("2")
        time.sleep(1 * SLOW)
        vm.type("1")  # the built-in engine, then the time zone (Esc: UTC), then the chat
        time.sleep(3 * SLOW)
        vm.cmd("sendkey esc")
        time.sleep(2 * SLOW)
        vm.type("/key new\n")
        time.sleep(1 * SLOW)
        vm.shot("3-confirm")
        vm.type("\n")
        time.sleep(3 * SLOW)
        second = disk_key(d)
        vm.shot("4-new-key")
        check(second != first, "/key new makes another")
        check(vm.get("/v1/llmos/tools", first)[0] == 401, "the old key is refused")
        check(vm.get("/v1/llmos/tools", second)[0] == 200, "the new key works")
        vm.type("\n")
        time.sleep(1 * SLOW)
        vm.type("/key\n")
        time.sleep(2 * SLOW)
        vm.shot("5-key-again")
        vm.silent(first, second)
        check("llmos-req" not in vm.text(), "the request is not logged either")
    finally:
        vm.stop()
    with open(os.path.join(OUT, "flutter.key"), "w") as f:
        f.write(f"1-key: {first}\n4-new-key, 5-key-again: {second}\n")
    return "compare flutter-1-*.png with flutter.key"


def s_flutter_norandom(port):
    vm = Vm("flutter-norandom", 1, MADE["auto-flutter"], port, cpu=CPU.replace(",+rdrand", "") + ",-rdrand", rng=False)
    try:
        vm.wait(r"\] first frame ")
        time.sleep(3 * SLOW)
        vm.shot("1-page")
        vm.shut_until(None, "api_key_unavailable")
    finally:
        vm.stop()
    return "look at flutter-norandom-1-1-page.png"


SCENARIOS = {k[2:].replace("_", "-"): v for k, v in list(globals().items()) if k.startswith("s_")}
NEEDS = {"bios": "auto", "uefi": "auto", "disk": "auto-data", "full": "auto-data", "hwrng": "auto", "busy": "auto-busy",
         "norandom": "auto", "headless": "auto-data", "given": "given", "open": "open", "default": "default",
         "flutter": "auto-flutter-data", "flutter-norandom": "auto-flutter"}


def run(name):
    t0 = time.time()
    try:
        note = SCENARIOS[name](PORT + 2 * list(SCENARIOS).index(name))
        ok = True
    except Exception as e:
        ok, note = False, str(e) if isinstance(e, Failed) else traceback.format_exc()
    finally:
        subprocess.run(["docker", "kill", f"{NAME}-{name}-1", f"{NAME}-{name}-2"], capture_output=True)
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {time.time() - t0:.0f} s  {note}", flush=True)
    return ok


def main():
    names = sys.argv[2:] or list(SCENARIOS)
    os.makedirs(OUT, exist_ok=True)
    refuses_both()
    workers = int(os.environ.get("WORKERS", "3"))
    with concurrent.futures.ThreadPoolExecutor(workers) as ex:
        need = sorted({NEEDS[n] for n in names})
        MADE.update(zip(need, ex.map(lambda n: iso(n, **ISOS[n]), need)))
        ok = list(ex.map(run, names))
    print(f"{sum(ok)} of {len(ok)} passed; screens and serial logs in {OUT}")
    sys.exit(0 if all(ok) else 1)


if __name__ == "__main__":
    main()
