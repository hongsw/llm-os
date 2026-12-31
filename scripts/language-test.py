#!/usr/bin/env python3
"""language-test.py [scenario ...]

The language of the first boot (docs/language.ko.md) in real guests, on the
serial console and over HTTP. Boots the image with scripts/run.sh, which has
no screen: a machine without one must not stop at the question either.
Every "switched off" below is a power cut the moment the step has its answer.

  nodisk    asked on every boot; while nobody answers, chats are served
  korean    Korean chosen and switched off: the next boot asks what comes
            next, in Korean. The backend chosen then, the time zone after it,
            and English typed in the chat all leave the language as it was.
            Without the admin token the network cannot change it
  oldlang   a setup.json from before with a language: nothing is asked
  oldnone   one without: asked once; backend and time zone stay
  cut       CUTS power cuts while languages are being saved without a pause:
            the last one confirmed (or the one on its way) is there, and so
            are backend and time zone

Default: all, WORKERS at a time. Environment: as run.sh, and CUTS=5,
WORKERS=3, PORT=18640 (a host port a scenario from here), UPSTREAM_PORT=18639,
NAME=llmos-lang. Needs the KVM host and Docker; exits 0 when all pass.
"""
import concurrent.futures, json, os, random, re, shutil, subprocess, sys, tempfile, threading, time, traceback
import urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = int(os.environ.get("PORT", "18640"))
UP_PORT = int(os.environ.get("UPSTREAM_PORT", "18639"))
NAME = os.environ.get("NAME", "llmos-lang")
CUTS = int(os.environ.get("CUTS", "5"))
UPSTREAM = f"http://10.0.2.2:{UP_PORT}/v1"
ADMIN = "language-test-admin-secret"
GATEWAY = [f"llmos.upstream={UPSTREAM}", "llmos.upstream_model=stub"]
SAVED = {"backend": "gateway", "upstream": UPSTREAM, "model": "stub", "tz": "Asia/Seoul"}

ASKED = r"1, 2 \+ Enter"
MENU = r"Type 1 or 2|1 또는 2"
PLACE = r"Where are you\?|어디에 계세요\?"
CHAT = r"/lang[^\n]*\n"


class Upstream(BaseHTTPRequestHandler):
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
        self._send({"object": "list", "data": [{"id": "stub", "object": "model"}]})

    def do_POST(self):
        self.rfile.read(int(self.headers["content-length"]))
        self._send({"id": "x", "object": "chat.completion", "created": 0, "model": "stub",
                    "choices": [{"index": 0, "finish_reason": "stop",
                                 "message": {"role": "assistant", "content": "ok"}}]})


class Failed(Exception):
    pass


def check(ok, what):
    if not ok:
        raise Failed(what)


class Vm:
    def __init__(self, name, port, volume, *cmdline):
        self.name, self.port, self.buf = f"{NAME}-{name}", port, b""
        env = dict(os.environ, NO_KEY="1", MODEL_IMG=volume or "", LLMOS_QEMU_NAME=self.name, HTTP_PORT=str(port))
        self.p = subprocess.Popen([ROOT + "/scripts/run.sh", "llmos.admin_token=" + ADMIN, *cmdline], env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        while b := self.p.stdout.read1(4096):
            self.buf += b

    def __enter__(self):
        return self

    def __exit__(self, *_):  # the power cut: nothing is flushed
        subprocess.run(["docker", "kill", self.name], capture_output=True)
        self.p.wait()

    def text(self, start=0):
        s = self.buf[start:].decode("utf-8", "replace").replace("\r", "")
        return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", s)

    def wait(self, pattern, timeout=120, start=0):
        end = time.time() + timeout
        while time.time() < end and self.p.poll() is None:
            if m := re.search(pattern, self.text(start)):
                return m[0]
            time.sleep(0.05)
        raise Failed(f"{self.name}: no {pattern!r}; last: {self.text(start)[-700:]!r}")

    def type(self, line, then):
        at = len(self.buf)
        self.p.stdin.write((line + "\r").encode())
        self.p.stdin.flush()
        return self.wait(then, 60, at)

    def http(self, method, path, body=None, token=None):
        h = {"content-type": "application/json"}
        if token:
            h["x-llmos-admin-token"] = token
        r = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", body and json.dumps(body).encode(),
                                   method=method, headers=h)
        try:
            with urllib.request.urlopen(r, timeout=30) as a:
                return a.status, json.loads(a.read()), a.headers.get("x-llmos-lang")
        except urllib.error.HTTPError as e:
            return e.code, None, None

    def setup(self):
        self.wait(r"LLMOS listening")
        for _ in range(50):
            try:
                return self.http("GET", "/v1/llmos/setup")[1]
            except OSError:
                time.sleep(0.1)
        raise Failed(f"{self.name}: no answer")

    def chat(self, text):
        return self.http("POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": text}]})


def volume(work, saved=None):
    os.makedirs(os.path.join(work, "src", "llmos"))
    if saved:
        with open(os.path.join(work, "src", "llmos", "setup.json"), "w") as f:
            json.dump(saved, f)
    v = os.path.join(work, "data.raw")
    subprocess.run([ROOT + "/scripts/mkconfig-volume.sh", os.path.join(work, "src"), v], check=True,
                   stdout=subprocess.DEVNULL)
    return v


def s_nodisk(port, work):
    for line, lang, then in [("2", "en", r"Where are you\?"), ("한국어", "ko", r"어디에 계세요\?")]:
        with Vm("nodisk", port, None, *GATEWAY) as vm:
            vm.wait(ASKED)
            check(vm.setup()["lang"] is None, "null while nobody has chosen")
            check(vm.chat("ok")[::2] == (200, "en"), "chats are served meanwhile")
            vm.type("", ASKED)
            vm.type(line, then)
            check(vm.setup()["lang"] == lang, lang)
            check(vm.chat("ok")[::2] == (200, lang), "a chat that shows no language gets the chosen one")


def s_korean(port, work):
    v = volume(work)
    with Vm("korean", port, v) as vm:
        vm.wait(ASKED)
        vm.type("1", r"1 또는 2")
    with Vm("korean", port, v) as vm:
        check(vm.wait(ASKED + "|" + MENU) == "1 또는 2", "the backend is asked for, in Korean")
        s = vm.setup()
        check(s["lang"] == "ko" and s["current"] is None and s["needed"], f"only the language: {s['current']}")
        for token in (None, "wrong"):
            code = vm.http("POST", "/v1/llmos/setup", {"lang": "en"}, token)[0]
            check(code in (401, 403), f"token {token}: {code}")
        check(vm.setup()["lang"] == "ko", "and nothing changed")
        code = vm.http("POST", "/v1/llmos/setup", {k: SAVED[k] for k in ("backend", "upstream", "model")}, ADMIN)[0]
        check(code == 200, f"the backend: {code}")
    with Vm("korean", port, v) as vm:
        check(vm.wait(ASKED + "|" + PLACE) == "어디에 계세요?", "then the time zone, in Korean")
        cur = vm.setup()["current"]
        check((cur["backend"], cur["lang"]) == ("gateway", "ko"), f"both: {cur}")
        vm.type("서울", r"대화|새 대화")
        vm.type("What is the capital of France?", r"pieces in")
        vm.type("/help", r"new chat")  # the screen follows
        check(vm.setup()["lang"] == "ko", "the choice does not")
    with Vm("korean", port, v) as vm:
        vm.wait(CHAT)
        check("새 대화" in vm.text() and not re.search(ASKED, vm.text()), "Korean again, nothing asked")
        cur = vm.setup()["current"]
        check((cur["backend"], cur["lang"], cur["tz"]) == ("gateway", "ko", "Asia/Seoul"), f"all three: {cur}")
        vm.type("/lang", ASKED + r"  \(Enter: 한국어")
        vm.type("2", r"new chat")
    with Vm("korean", port, v) as vm:
        vm.wait(CHAT)
        check("new chat" in vm.text(), "English since /lang")


def s_oldlang(port, work):
    with Vm("oldlang", port, volume(work, {**SAVED, "lang": "ko"})) as vm:
        vm.wait(CHAT)
        check("새 대화" in vm.text() and not re.search(ASKED, vm.text()), "nothing asked, in Korean")


def s_oldnone(port, work):
    v = volume(work, SAVED)
    with Vm("oldnone", port, v) as vm:
        vm.wait(ASKED)
        vm.type("1", r"새 대화")
    with Vm("oldnone", port, v) as vm:
        vm.wait(CHAT)
        check(not re.search(ASKED, vm.text()), "asked once only")
        cur = vm.setup()["current"]
        check({k: cur.get(k) for k in SAVED} == SAVED and cur["lang"] == "ko", f"all kept: {cur}")


def s_cut(port, work):
    v, may, saves = volume(work, {**SAVED, "lang": "en"}), {"en"}, 0
    for n in range(CUTS + 1):
        with Vm("cut", port, v) as vm:
            s = vm.setup()
            cur = s["current"] or {}
            check(s["lang"] in may, f"after cut {n}: {s['lang']}, not {may}")
            check({k: cur.get(k) for k in SAVED} == SAVED, f"after cut {n}: {cur}")
            if n == CUTS:
                break
            state, stop = [s["lang"], None], threading.Event()  # confirmed, on its way

            def save():
                nonlocal saves
                while not stop.is_set():
                    state[1] = "en" if state[0] == "ko" else "ko"
                    try:
                        if vm.http("POST", "/v1/llmos/setup", {"lang": state[1]}, ADMIN)[0] != 200:
                            return
                    except OSError:
                        return
                    state[0], saves = state[1], saves + 1

            t = threading.Thread(target=save)
            t.start()
            time.sleep(random.uniform(0.3, 1.5))
        stop.set()
        t.join(35)
        may = set(state)
    return f"{CUTS} cuts, {saves} saves confirmed"


SCENARIOS = {k[2:]: v for k, v in list(globals().items()) if k.startswith("s_")}


def run(name):
    t0 = time.time()
    work = tempfile.mkdtemp(prefix="llmos-lang-", dir=os.path.join(ROOT, "build"))
    try:
        note, ok = SCENARIOS[name](PORT + list(SCENARIOS).index(name), work) or "", True
    except Exception as e:
        ok, note = False, str(e) if isinstance(e, Failed) else traceback.format_exc()
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {time.time() - t0:.0f} s  {note}", flush=True)
    return ok


def main():
    srv = ThreadingHTTPServer(("0.0.0.0", UP_PORT), Upstream)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    with concurrent.futures.ThreadPoolExecutor(int(os.environ.get("WORKERS", "3"))) as ex:
        ok = list(ex.map(run, sys.argv[1:] or list(SCENARIOS)))
    print(f"kernel={os.environ.get('KERNEL', 'asterinas')} {sum(ok)} of {len(ok)} passed")
    return 0 if all(ok) else 1


if __name__ == "__main__":
    sys.exit(main())
