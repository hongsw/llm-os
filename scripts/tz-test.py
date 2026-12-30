#!/usr/bin/env python3
"""tz-test.py [place]

The first-boot time zone (docs/timezone.ko.md) in a real guest, across a
reboot. Makes a fresh data volume (scripts/mkconfig-volume.sh), starts a
small OpenAI-compatible upstream on the host that records what it is sent,
and boots the image twice with scripts/run.sh in gateway mode
(llmos.upstream=, so the first screens ask only for language and time zone):

  boot 1  chooses the language of <place> on the serial console, waits for the
          time zone question in it, types
          <place> (default 서울) and Enter, reads GET /v1/llmos/setup, sends
          one chat request through the guest and keeps the system message the
          upstream received.
  boot 2  same volume: neither question comes back, the chat intro shows
          the local time, GET still has the zone, and the upstream again gets
          the current-time line.

HOLD=<seconds> keeps each guest running that long after the checks before
QEMU is stopped (a power cut, not a shutdown: the image has none).

Prints one JSON object per boot and exits 0 when both boots behave. Same
environment as run.sh (KERNEL, HTTP_PORT, ...). Needs the KVM host and Docker.
"""
import json, os, re, subprocess, sys, tempfile, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = os.environ.get("HTTP_PORT", "18080")
UP_PORT = int(os.environ.get("UPSTREAM_PORT", "18384"))
HOLD = float(os.environ.get("HOLD", "0"))  # seconds to keep each guest up before switching it off
PLACE = sys.argv[1] if len(sys.argv) > 1 else "서울"
LANG = "ko" if re.search("[가-힣]", PLACE) else "en"
LANG_ASKED = r"1, 2 \+ Enter"
SEEN = []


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
        req = json.loads(self.rfile.read(int(self.headers["content-length"])))
        SEEN.append(req.get("messages"))
        self._send({"id": "x", "object": "chat.completion", "created": 0, "model": "stub",
                    "choices": [{"index": 0, "finish_reason": "stop",
                                 "message": {"role": "assistant", "content": "ok"}}]})


def get(path):
    with urllib.request.urlopen("http://127.0.0.1:%s%s" % (PORT, path), timeout=10) as r:
        return json.loads(r.read())


def chat():
    body = json.dumps({"model": "stub", "messages": [{"role": "user", "content": "what time is it?"}]}).encode()
    req = urllib.request.Request("http://127.0.0.1:%s/v1/chat/completions" % PORT, body,
                                 {"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        r.read()
    system = [m["content"] for m in (SEEN[-1] or []) if m.get("role") == "system"]
    return system[0] if system else None


def boot(volume, n):
    name = "llmos-tz-test-" + PORT
    env = dict(os.environ, NO_KEY="1", MODEL_IMG=volume, LLMOS_QEMU_NAME=name)
    vm = subprocess.Popen([ROOT + "/scripts/run.sh", "llmos.upstream=http://10.0.2.2:%d/v1" % UP_PORT,
                           "llmos.upstream_model=stub"],
                          env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = []

    def console():
        for raw in vm.stdout:
            log.append(re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", raw.decode(errors="replace")).rstrip())

    threading.Thread(target=console, daemon=True).start()

    def wait(pattern, secs):
        end = time.time() + secs
        while time.time() < end:
            if any(re.search(pattern, l) for l in log):
                return True
            time.sleep(0.2)
        return False

    row = {"boot": n}
    try:
        row["listening"] = wait(r"LLMOS listening", 120)
        # The chat prompt or a question, whichever comes.
        wait(LANG_ASKED + r"|Where are you\?|어디에 계세요\?|Local time:|현지 시각:", 30)
        row["asked_language"] = any(re.search(LANG_ASKED, l) for l in log)
        if row["asked_language"]:
            vm.stdin.write(b"1\r" if LANG == "ko" else b"2\r")
            vm.stdin.flush()
        wait(r"Where are you\?|어디에 계세요\?|Local time:|현지 시각:", 30)
        time.sleep(1)
        row["asked"] = any(re.search(r"Where are you\?|어디에 계세요\?", l) for l in log)
        if row["asked"]:
            vm.stdin.write((PLACE + "\r").encode())
            vm.stdin.flush()
            row["set_line"] = wait(r"Time zone: |시간대: ", 15) and \
                next(l for l in log if re.search(r"Time zone: |시간대: ", l)).strip()
        wait(r"Local time: |현지 시각: ", 15)
        row["local_line"] = next((l.strip() for l in log if re.search(r"Local time: |현지 시각: ", l)), None)
        setup = get("/v1/llmos/setup")
        row["setup_current"] = setup.get("current")
        row["setup_lang"] = setup.get("lang")
        row["setup_configured_by"] = setup.get("configured_by")
        row["timezones"] = len(setup.get("timezones") or [])
        row["model_system"] = chat()
        if HOLD:
            time.sleep(HOLD)
        return row
    except Exception as e:
        row["error"] = repr(e)
        return row
    finally:
        vm.terminate()
        try:
            vm.wait(10)
        except subprocess.TimeoutExpired:
            vm.kill()
        subprocess.run(["docker", "rm", "-f", name], capture_output=True)
        row["console_tail"] = [l for l in log if l.strip()][-12:]


def main():
    srv = ThreadingHTTPServer(("0.0.0.0", UP_PORT), Upstream)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    work = tempfile.mkdtemp(prefix="llmos-tz-", dir=os.path.join(ROOT, "build"))
    os.makedirs(os.path.join(work, "src", "llmos"))
    volume = os.path.join(work, "data.raw")
    subprocess.run([ROOT + "/scripts/mkconfig-volume.sh", os.path.join(work, "src"), volume], check=True,
                   stdout=subprocess.DEVNULL)
    rows = [boot(volume, 1), boot(volume, 2)]
    for r in rows:
        print(json.dumps(r, ensure_ascii=False), flush=True)
    first, second = rows
    tz = (first.get("setup_current") or {}).get("tz")
    ok = (first.get("asked_language") and not second.get("asked_language")
          and first.get("setup_lang") == second.get("setup_lang") == LANG
          and first.get("asked") and tz and not second.get("asked")
          and (second.get("setup_current") or {}).get("tz") == tz
          and second.get("local_line") and tz in (second.get("model_system") or ""))
    print("kernel=%s place=%s tz=%s %s" % (os.environ.get("KERNEL", "asterinas"), PLACE, tz, "ok" if ok else "FAILED"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
