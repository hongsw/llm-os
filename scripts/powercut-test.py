#!/usr/bin/env python3
"""powercut-test.py

Is what the guest saved still there after the power is cut right after the
save? Makes a fresh data volume (scripts/mkconfig-volume.sh) and boots the
image with scripts/run.sh several times on it, stopping QEMU (a power cut,
not a shutdown: the image has none) the moment each step has its answer:

  boot 1  POST /v1/llmos/setup: the language alone, then gateway, an upstream
          on the host and an API key.
          Power cut as soon as the 200 comes back.
  boot 2  GET /v1/llmos/setup must have both choices and has_api_key; a chat
          must reach the upstream with that key; the audit log must have the
          boot records of boot 1 and 2. Then POST again with a second key
          (an overwrite, not a new file) and cut.
  boot 3  the second key, and three boot records.

Each boot's own boot record is fsynced before the HTTP server answers, so a
cut right after boot k still has to leave k records. The serial console is
also searched for ext2/ext4 errors and the state log for :degraded.

ROUNDS=<n> repeats the whole thing on n fresh volumes (default 3).
CONSOLE_DIR=<dir> appends each boot's serial console to <dir>/boot<k>-<port>.log. Same
environment as run.sh (KERNEL=asterinas|linux-min, HTTP_PORT, ...). Prints
one JSON row per boot and a summary line; exits 0 when every round kept
everything. Needs the KVM host and Docker.
"""
import json, os, re, subprocess, sys, tempfile, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = os.environ.get("HTTP_PORT", "18080")
UP_PORT = int(os.environ.get("UPSTREAM_PORT", "18385"))
ROUNDS = int(os.environ.get("ROUNDS", "3"))
KERNEL = os.environ.get("KERNEL", "asterinas")
SECRET = "powercut-test-admin-secret"
UPSTREAM = "http://10.0.2.2:%d/v1" % UP_PORT
FS_ERROR = re.compile(r"EXT[24]-fs (error|warning)|doubly allocated|writes refused|degraded", re.I)
AUTH = []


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
        AUTH.append(self.headers.get("authorization"))
        self._send({"id": "x", "object": "chat.completion", "created": 0, "model": "stub",
                    "choices": [{"index": 0, "finish_reason": "stop",
                                 "message": {"role": "assistant", "content": "ok"}}]})


def http(method, path, body=None, headers=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request("http://127.0.0.1:%s%s" % (PORT, path), data, method=method,
                                 headers=dict({"content-type": "application/json"}, **(headers or {})))
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())


def save(key):
    t0 = time.time()
    r = http("POST", "/v1/llmos/setup",
             {"backend": "gateway", "upstream": UPSTREAM, "model": "stub", "api_key": key},
             {"x-llmos-admin-token": SECRET})
    return r.get("saved"), round(time.time() - t0, 3)


def chat_key():
    n = len(AUTH)
    http("POST", "/v1/chat/completions", {"model": "stub", "messages": [{"role": "user", "content": "hi"}]})
    return AUTH[n] if len(AUTH) > n else None


def boot(volume, n, step):
    name = "llmos-powercut-" + PORT
    env = dict(os.environ, NO_KEY="1", MODEL_IMG=volume, LLMOS_QEMU_NAME=name)
    vm = subprocess.Popen([ROOT + "/scripts/run.sh", "llmos.admin_token=" + SECRET],
                          env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = []

    def console():
        for raw in vm.stdout:
            log.append(re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", raw.decode(errors="replace")).rstrip())

    threading.Thread(target=console, daemon=True).start()
    row = {"boot": n}
    try:
        end = time.time() + 180
        while time.time() < end and not any("LLMOS listening" in l for l in log):
            time.sleep(0.2)
        time.sleep(0.5)
        step(row)
    except Exception as e:
        row["error"] = repr(e)
    finally:
        vm.kill()  # the power cut: run.sh and QEMU go at once, nothing is flushed
        subprocess.run(["docker", "rm", "-f", name], capture_output=True)
        try:
            vm.wait(10)
        except subprocess.TimeoutExpired:
            pass
        row["fs_errors"] = [l.strip() for l in log if FS_ERROR.search(l)][:5]
        if "error" in row:
            row["console_tail"] = [l for l in log if l.strip()][-12:]
        if os.environ.get("CONSOLE_DIR"):
            with open(os.path.join(os.environ["CONSOLE_DIR"], "boot%d-%s.log" % (n, PORT)), "a") as f:
                f.write("\n".join(log) + "\n")
    return row


def look(row, key, boots):
    s = http("GET", "/v1/llmos/setup")
    cur = s.get("current") or {}
    row["backend"] = cur.get("backend")
    row["lang"] = s.get("lang")
    row["has_api_key"] = s.get("has_api_key")
    a = http("GET", "/v1/llmos/audit")
    row["boot_records"] = sum(1 for e in a.get("data", []) if e.get("change") == "boot")
    row["persistence"] = (a.get("persistence") or {}).get("mode")
    row["integrity"] = a.get("integrity")
    try:
        row["key_sent"] = chat_key() == "Bearer " + key
    except Exception as e:  # no gateway after a lost setting: the chat has nowhere to go
        row["key_sent"] = False
        row["chat_error"] = repr(e)
    row["ok"] = (row["lang"] == "ko" and cur.get("backend") == "gateway" and cur.get("upstream") == UPSTREAM and
                 row["has_api_key"] and row["key_sent"] and row["boot_records"] == boots)


def round_(r):
    work = tempfile.mkdtemp(prefix="llmos-powercut-", dir=os.path.join(ROOT, "build"))
    os.makedirs(os.path.join(work, "src", "llmos"))
    volume = os.path.join(work, "data.raw")
    subprocess.run([ROOT + "/scripts/mkconfig-volume.sh", os.path.join(work, "src"), volume], check=True,
                   stdout=subprocess.DEVNULL)
    k1, k2 = "sk-powercut-%d-a" % r, "sk-powercut-%d-b" % r

    def b1(row):
        http("POST", "/v1/llmos/setup", {"lang": "ko"}, {"x-llmos-admin-token": SECRET})
        row["saved"], row["save_s"] = save(k1)
        row["ok"] = row["saved"] is True

    def b2(row):
        look(row, k1, 2)
        row["saved"], row["save_s"] = save(k2)
        row["ok"] = row["ok"] and row["saved"] is True

    def b3(row):
        look(row, k2, 3)

    rows = [boot(volume, 1, b1), boot(volume, 2, b2), boot(volume, 3, b3)]
    for row in rows:
        row["round"] = r
        print(json.dumps(row, ensure_ascii=False), flush=True)
    ok = all(row.get("ok") for row in rows) and not any(row["fs_errors"] for row in rows)
    subprocess.run(["rm", "-rf", work])
    return ok


def main():
    srv = ThreadingHTTPServer(("0.0.0.0", UP_PORT), Upstream)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    results = [round_(r) for r in range(1, ROUNDS + 1)]
    print("kernel=%s rounds=%d kept=%d %s" % (KERNEL, ROUNDS, sum(results), "ok" if all(results) else "FAILED"))
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
