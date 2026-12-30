"""vmtest.py: what scripts/smoke-test.py and scripts/e2e-test.py share.

Boots the image on either kernel with the same machine (q35, 2 vCPUs, std VGA,
NVMe data disk, virtio-net), keeps the evidence (serial log, screens,
result.json) in one directory a boot, and has the judges: functions that take
what the machine said and raise `Failed` with a reason. The judges do not
know the kernel, so both kernels are held to the same rules
(docs/testing.ko.md). scripts/vmtest_test.py feeds them broken answers.

The kernels start differently, because that is how they get a framebuffer:
Asterinas from the GRUB ISO of scripts/mkusb.sh, linux-min with QEMU's -kernel
and vga=0x343 (docs/no-asterinas.md).

Nothing here tries a failed step again. Waiting for a state has one deadline,
and running into it is the failure. Standard library only.
"""
import hashlib, json, os, re, shutil, socket, subprocess, sys, threading, time
import urllib.error, urllib.request, zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.abspath(os.environ.get("BUILD", os.path.join(ROOT, "build")))
KERNELS = {"asterinas": "asterinas/aster-nix-osdk-bin", "linux-min": "vmlinuz-min"}
KVM = os.access("/dev/kvm", os.R_OK | os.W_OK)
# Emulation (TCG) runs the same checks, only slower; result.json says which.
SLOW = 1 if KVM else float(os.environ.get("TCG_SLOW", "12"))
KEYS = {" ": "spc", "\n": "ret", "/": "slash", "-": "minus", ".": "dot", "?": "shift-slash"}

# On the serial port, any of these ends the test at once. Not in it: a model
# that is missing on purpose (the E2E flows with a fake engine).
FATAL = re.compile(
    r"Kernel panic|Uncaught panic|panicked at|Crash dump is being written|beam\.smp killed by|\[init\] rebooting"
    r"|LLMOS nif +NOT loaded|echo=MISMATCH|doubly allocated|EXT[24]-fs error"
    r"|LLMOS ui=flutter exited status=\d+; (?:again|\d+ starts)", re.I)
BG = (0x0B, 0x0F, 0x14)  # _bg in ui/flutter/lib/main.dart


class Failed(Exception):
    pass


def check(ok, what):
    if not ok:
        raise Failed(what)


# ------------------------------------------------------------------ judges

def judge_serial(text, model=True):
    m = FATAL.search(text) or (model and re.search(r"LLMOS model_error.*", text))
    check(not m, m and "on the serial port: " + m.group(0).strip())


def judge_models(body):
    ids = [m.get("id") for m in body.get("data") or []]
    check(body.get("object") == "list" and ids and all(isinstance(i, str) and i for i in ids),
          f"no model in /v1/models: {body}")
    return ids


def judge_stream(content_type, lines):
    """One streamed chat answer, by its form and never by its words."""
    check((content_type or "").startswith("text/event-stream"), f"content-type {content_type!r}")
    data = [l[6:] for l in lines if l.startswith("data: ")]
    check(data and data[-1] == "[DONE]", f"the stream did not end with [DONE]: {data[-1:]}")
    events = [json.loads(d) for d in data[:-1]]
    for e in events:
        check("error" not in e, f"an error in the stream: {e.get('error')}")
    choices = [c for e in events for c in e.get("choices") or []]
    text = "".join((c.get("delta") or {}).get("content") or "" for c in choices)
    ends = [c["finish_reason"] for c in choices if c.get("finish_reason")]
    check(text.strip(), "the answer has no text")
    check("\ufffd" not in text, "the answer has broken UTF-8")
    check(ends in (["stop"], ["length"]), f"finish_reason {ends}, expected one stop or length")
    usage = next((e["usage"] for e in reversed(events) if e.get("usage")), None)
    check(usage, "no usage, though the request asked for it")
    p, c = usage.get("prompt_tokens"), usage.get("completion_tokens")
    check(p and p > 0 and c and c > 0, f"token counts in usage: {usage}")
    return {"text": text, "finish_reason": ends[0], "prompt_tokens": p, "completion_tokens": c}


def judge_screen(w, h, rgb):
    """The Flutter screen: its background, with something drawn on it. A black
    screen, the text console and an empty first frame all fail."""
    check((w, h) == (800, 600), f"screen is {w}x{h}, expected 800x600")
    px = [rgb[i:i + 3] for i in range(0, len(rgb), 3 * 7)]  # every 7th pixel
    bg = sum(p == bytes(BG) for p in px) / len(px)
    drawn = sum(max(p) > 0x80 for p in px) / len(px)
    check(bg > 0.3, f"only {bg:.0%} of the screen has the background of the Flutter screen")
    check(drawn > 0.002, f"nothing is drawn on the screen ({drawn:.2%} bright)")
    return {"background": round(bg, 3), "bright": round(drawn, 4)}


def judge_audit(body, boots):
    """The audit log on disk: its hash chain is whole, no number is missing or
    used twice, one `boot` entry a boot."""
    check((body.get("persistence") or {}).get("mode") == "disk", f"persistence {body.get('persistence')}")
    integrity = body.get("integrity") or {}
    check(integrity.get("audit") == "ok", f"integrity {integrity}")
    seq = [e["seq"] for e in body["data"]]
    check(seq == list(range(seq[0], seq[0] + len(seq))) if seq else False, f"audit numbers {seq}")
    n = sum(e["change"] == "boot" for e in body["data"])
    check(n == boots, f"{n} boot entries after {boots} boots")
    return body["data"]


# --------------------------------------------------------------- evidence

def png(path, w, h, rgb):
    def chunk(kind, data):
        return len(data).to_bytes(4, "big") + kind + data + zlib.crc32(kind + data).to_bytes(4, "big")
    rows = b"".join(b"\0" + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", w.to_bytes(4, "big") + h.to_bytes(4, "big") + b"\x08\x02\0\0\0")
                + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while b := f.read(1 << 20):
            h.update(b)
    return h.hexdigest()


class Run:
    """The steps of one test on one kernel, timed, and result.json."""

    def __init__(self, name, kernel, out):
        self.out = out
        shutil.rmtree(out, ignore_errors=True)
        os.makedirs(out)
        self.t0 = time.time()
        self.r = {"test": name, "kernel": kernel, "accel": "kvm" if KVM else "tcg", "ok": False,
                  "sha256": {f: sha256(os.path.join(BUILD, f)) for f in (KERNELS[kernel], "initramfs.cpio.gz")},
                  "host_load": os.getloadavg()[0], "steps": []}

    def step(self, name, fn, *args):
        t = time.time()
        row = {"step": name, "ok": False}
        self.r["steps"].append(row)
        try:
            info = fn(*args)
            row["ok"] = True
            if isinstance(info, dict):
                row.update({k: v for k, v in info.items() if k not in row})
            return info
        except Exception as e:
            row["error"] = f"{type(e).__name__}: {e}" if not isinstance(e, Failed) else str(e)
            raise
        finally:
            row["seconds"] = round(time.time() - t, 2)
            print(f"[{self.r['test']} {self.r['kernel']} {self.r['accel']}] {'ok  ' if row['ok'] else 'FAIL'} "
                  f"{row['seconds']:7.2f} s  {name}" + ("" if row["ok"] else ": " + row["error"]), flush=True)

    def finish(self, ok):
        self.r["ok"] = ok
        self.r["seconds"] = round(time.time() - self.t0, 1)
        with open(os.path.join(self.out, "result.json"), "w") as f:
            json.dump(self.r, f, ensure_ascii=False, indent=1)
        print(f"{'PASS' if ok else 'FAIL'} {self.r['test']} on {self.r['kernel']} ({self.r['accel']}) "
              f"in {self.r['seconds']} s; evidence: {os.path.relpath(self.out)}", flush=True)
        return ok


# ---------------------------------------------------------------- machine

def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


# The tests use the API without a key, on 127.0.0.1. Said for both kernels: left
# alone the machine makes itself a key, except from an image of mkusb.sh.
OPEN = "llmos.api_key_auto=0"


def make_iso(kernel, out, cmdline):
    """The boot image for Asterinas; None for linux-min, which needs none."""
    if kernel != "asterinas":
        return None
    path = os.path.join(out, "boot.iso")
    r = subprocess.run([ROOT + "/scripts/mkusb.sh", path], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       env=dict(os.environ, BUILD=BUILD, KERNEL=os.path.join(BUILD, KERNELS[kernel]),
                                MODEL="", DATA="auto", TIMEOUT="0", THREADS="1", API_KEY="", EXTRA=f"{OPEN} {cmdline}"))
    check(r.returncode == 0, "mkusb.sh: " + r.stdout.decode(errors="replace")[-800:])
    return path


def empty_disk(path, mb=32):
    """An ext2 volume with nothing on it, in the only layout Asterinas mounts
    (scripts/mkmodel-volume.sh)."""
    with open(path, "wb") as f:
        f.truncate(mb << 20)
    subprocess.run(["mke2fs", "-q", "-F", "-t", "ext2", "-b", "4096", "-L", "llmos-models",
                    "-O", "^dir_index,^resize_inode,^ext_attr", path], check=True)
    return path


class Vm:
    def __init__(self, kernel, out, tag, disk, iso=None, cmdline="", mem="3072M", model=True):
        self.out, self.tag, self.model = out, tag, model
        self.port, mon = free_port(), free_port()
        self.name = f"llmos-vmtest-{os.getpid()}-{kernel}-{tag}"
        self.buf, self.lock, self.mon = b"", threading.Lock(), None
        accel, cpu = ("kvm", "host,+x2apic") if KVM else ("tcg,thread=multi", "Haswell-v4,+x2apic,+rdrand")
        args = ["-machine", "q35,kernel-irqchip=split", "-accel", accel, "-cpu", cpu,
                "-smp", "2", "-m", mem, "-vga", "std", "-display", "none", "-serial", "stdio", "-no-reboot",
                "-monitor", f"tcp:127.0.0.1:{mon},server=on,wait=off",
                "-netdev", f"user,id=n0,hostfwd=tcp:127.0.0.1:{self.port}-:8080",
                "-device", "virtio-net-pci,netdev=n0,disable-legacy=on,disable-modern=off",
                "-device", "virtio-rng-pci,disable-legacy=on,disable-modern=off",
                "-drive", f"if=none,id=d1,format=raw,file={disk}", "-device", "nvme,drive=d1,serial=llmos0001"]
        if iso:
            args += ["-cdrom", iso, "-boot", "d"]
        else:
            args += ["-kernel", os.path.join(BUILD, KERNELS[kernel]), "-initrd", os.path.join(BUILD, "initramfs.cpio.gz"),
                     "-append", "console=ttyS0 quiet loglevel=3 rdinit=/init vga=0x343 uniapp.mode=app uniapp.data=auto "
                                f"llmos.threads=1 {OPEN} {cmdline}"]
        self.monport = mon
        self.log = open(os.path.join(out, tag + ".serial.log"), "wb")
        self.t0 = time.time()
        self.p = subprocess.Popen([ROOT + "/scripts/qemu.sh"] + args, cwd=out, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  env=dict(os.environ, LLMOS_QEMU_NAME=self.name))
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self):
        while b := self.p.stdout.read1(4096):
            with self.lock:
                self.buf += b
            self.log.write(b)
            self.log.flush()

    def text(self):
        with self.lock:
            s = self.buf.decode("utf-8", "replace")
        return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", s).replace("\r", "")

    def until(self, what, fn, timeout):
        """Until `fn` returns something true. The deadline (longer without KVM),
        a fatal line or the end of QEMU is a failure."""
        end, last = time.time() + timeout * SLOW, None
        while True:
            judge_serial(self.text(), self.model)
            try:
                if r := fn():
                    return r
            except (OSError, Failed) as e:
                last = e
            check(self.p.poll() is None, f"QEMU ended while waiting for {what}: {self.text()[-400:]!r}")
            check(time.time() < end, f"no {what} within {timeout * SLOW:.0f} s" + (f" (last: {last})" if last else ""))
            time.sleep(0.1 if KVM else 0.5)

    def serial(self, pattern, timeout):
        m = self.until(repr(pattern), lambda: re.search(pattern, self.text()), timeout)
        return {"since_start_s": round(time.time() - self.t0, 2), "line": m.group(0).strip()[:200]}

    # ------------------------------------------------------------- HTTP
    def http(self, method, path, body=None, token=None, timeout=60):
        """(status, parsed JSON or text)"""
        h = {"content-type": "application/json", **({"x-llmos-admin-token": token} if token else {})}
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", method=method, headers=h,
                                     data=None if body is None else json.dumps(body).encode())
        try:
            with urllib.request.urlopen(req, timeout=timeout * SLOW) as r:
                code, raw = r.status, r.read().decode()
        except urllib.error.HTTPError as e:
            code, raw = e.code, e.read().decode()
        try:
            return code, json.loads(raw)
        except ValueError:
            return code, raw

    def get(self, path):
        code, body = self.http("GET", path, timeout=10)
        check(code == 200, f"GET {path}: HTTP {code} {body}")
        return body

    def stream(self, messages, max_tokens):
        """One streamed chat: content type and the lines of the answer."""
        body = {"messages": messages, "stream": True, "max_tokens": max_tokens, "temperature": 0,
                "stream_options": {"include_usage": True}}
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}/v1/chat/completions", json.dumps(body).encode(),
                                     {"content-type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=120 * SLOW) as r:
                return r.headers["content-type"], r.read().decode("utf-8", "replace").splitlines()
        except urllib.error.HTTPError as e:
            raise Failed(f"chat: HTTP {e.code} {e.read().decode()[:300]}")

    # ------------------------------------------- the QEMU monitor: keys, screen
    def cmd(self, c):
        if not self.mon:
            self.mon = socket.create_connection(("127.0.0.1", self.monport), timeout=20)
            self._answer()
        self.mon.sendall(c.encode() + b"\n")
        self._answer()

    def _answer(self):
        b = b""
        while not b.endswith(b"(qemu) "):
            r = self.mon.recv(4096)
            check(r, "the QEMU monitor closed")
            b += r

    def keys(self, text):
        for ch in text:
            self.cmd("sendkey " + (KEYS.get(ch) or ("shift-" + ch.lower() if ch.isupper() else ch)))
            time.sleep(0.12 if KVM else 0.4)

    def shot(self, name=None):
        ppm = os.path.join(self.out, self.tag + ".ppm")
        self.cmd("screendump " + ppm)
        end = time.time() + 10
        while True:
            try:
                with open(ppm, "rb") as f:
                    magic, size, _, rgb = f.read().split(b"\n", 3)
                w, h = map(int, size.split())
                if magic == b"P6" and len(rgb) == w * h * 3:
                    break
            except (OSError, ValueError):
                pass
            check(time.time() < end, "no screendump")
            time.sleep(0.05)
        os.remove(ppm)
        if name:
            png(os.path.join(self.out, f"{self.tag}-{name}.png"), w, h, rgb)
        return w, h, rgb

    def new_screen(self, before, name, timeout=20):
        """Waits until the screen under the top bar (it has a clock) is another
        one than `before` and has stopped changing."""
        body, last = (lambda s: s[2][800 * 40 * 3:]), [before]

        def look():
            now = self.shot()
            still = body(now) == body(last[0]) != body(before)
            last[0] = now
            return still
        self.until("new screen " + name, look, timeout)
        png(os.path.join(self.out, f"{self.tag}-{name}.png"), *last[0])

    def screen(self, name, timeout=30):
        """The first Flutter screen that passes `judge_screen`, saved as `name`."""
        self.serial(r"LLMOS ui \| .*first frame.*", timeout)
        last = []

        def look():
            last[:] = self.shot()
            return judge_screen(*last)
        try:
            return self.until("Flutter screen", look, timeout)
        finally:
            if last:
                png(os.path.join(self.out, f"{self.tag}-{name}.png"), *last)

    def off(self):
        """The power cut: QEMU is killed. The image has no shutdown."""
        try:
            self.p.kill()
            subprocess.run(["docker", "rm", "-f", self.name], capture_output=True)
        except OSError:
            pass  # no Docker: QEMU was the host's
        self.p.wait()
        self.reader.join(5)
        if self.mon:
            self.mon.close()
        self.log.close()


# ------------------------------------------------------------ fake engine

class FakeEngine:
    """An OpenAI-compatible server on the host for gateway mode, for what must
    not depend on what a model says. It keeps every request. The user's words
    `CALL {...}` make it call llmos_set_generation with those arguments; any
    other message gets the text of `MARK`."""
    MARK = "fake-engine-says-hello"

    def __init__(self):
        fake, self.requests = self, []

        class H(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a):
                pass

            def _send(self, obj):
                b = json.dumps(obj).encode()
                self.send_response(200)
                self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)

            def do_GET(self):
                self._send({"object": "list", "data": [{"id": "fake", "object": "model"}]})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["content-length"])))
                fake.requests.append({"auth": self.headers.get("authorization"), "body": body})
                last = body["messages"][-1]
                m = last["role"] == "user" and re.search(r"CALL (\{.*\})", str(last.get("content")))
                msg = {"role": "assistant", "content": fake.MARK}
                if m:
                    msg = {"role": "assistant", "content": None, "tool_calls": [
                        {"id": "call_1", "type": "function",
                         "function": {"name": "llmos_set_generation", "arguments": m.group(1)}}]}
                self._send({"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
                            "choices": [{"index": 0, "finish_reason": "tool_calls" if m else "stop", "message": msg}],
                            "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}})

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        # 10.0.2.2 is the host, seen from the guest.
        self.url = f"http://10.0.2.2:{self.srv.server_port}/v1"
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def close(self):
        self.srv.shutdown()


# ------------------------------------------------------------------- main

def main(name, tests, argv=None):
    """`tests`: {name: function(run, kernel)}. One kernel after the other."""
    import argparse
    ap = argparse.ArgumentParser(description=(sys.modules["__main__"].__doc__ or "").split("\n\n")[0])
    ap.add_argument("tests", nargs="*", metavar="test", help="default all: " + ", ".join(tests))
    ap.add_argument("--kernel", default=",".join(KERNELS), help="default %(default)s")
    ap.add_argument("--out", default=os.path.join(BUILD, name))
    ap.add_argument("--require-kvm", action="store_true", help="fail instead of falling back to emulation")
    a = ap.parse_args(argv)
    kernels = a.kernel.split(",")
    for t in a.tests:
        t in tests or ap.error(f"no such test: {t}")
    for k in kernels:
        k in KERNELS or ap.error(f"no such kernel: {k}")
        for f in (KERNELS[k], "initramfs.cpio.gz"):
            os.path.exists(os.path.join(BUILD, f)) or sys.exit(f"missing {BUILD}/{f}: scripts/build.sh, scripts/build-linux-min.sh")
    if not KVM:
        why = "there is no /dev/kvm" if not os.path.exists("/dev/kvm") else "this user may not open /dev/kvm"
        if a.require_kvm:
            sys.exit(f"--require-kvm: {why}")
        print(f"note: {why}; emulating (TCG), deadlines x{SLOW:g}. The times say nothing about KVM.", flush=True)
    bad = []
    for k in kernels:
        for t in a.tests or tests:
            run = Run(t, k, os.path.join(os.path.abspath(a.out), f"{t}-{k}"))
            ok = False
            try:
                tests[t](run, k)
                ok = True
            except Exception as e:
                # The step has said what; a failure outside a step has not.
                if not run.r["steps"] or run.r["steps"][-1]["ok"]:
                    run.r["error"] = f"{type(e).__name__}: {e}"
                    print(run.r["error"], flush=True)
            run.finish(ok) or bad.append(f"{t} on {k}")
    if bad:
        print("FAILED: " + ", ".join(bad))
    return 1 if bad else 0
