#!/usr/bin/env python3
"""usb-boot-test.py [image] [boots]     (default build/usb/llmos-usb.iso, 1)

Boots the scripts/mkusb.sh image with scripts/run-usb.sh (USB stick on xHCI,
OVMF unless FIRMWARE=bios), takes the default GRUB entry, and measures, in
seconds since QEMU was started:

  serial      first byte on the serial console (firmware)
  listening   "LLMOS listening" on the serial console
  healthz     first 200 from /healthz, polled from the host every 100 ms
  ready       /v1/llmos/status reports ready (built-in: model loaded)
  first_token first non-empty delta of one streamed chat request
  done        "data: [DONE]"

The host-side /healthz poll is the method meant for a real machine with no
serial port (docs/n100-baremetal.md). Same environment as run-usb.sh
(FIRMWARE, MEM, SMP, HTTP_PORT), and API_KEY: the key the image was made with
(mkusb.sh API_KEY=; an image made without one makes a key nobody here can
read, so give both the same). Standard library only; run on the KVM host.
"""
import json, os, statistics, subprocess, sys, threading, time, urllib.error, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = os.environ.get("HTTP_PORT", "18080")
BASE = "http://127.0.0.1:" + PORT
NAME = os.environ.get("LLMOS_QEMU_NAME", "llmos-qemu-usb-test")
KEY = os.environ.get("API_KEY")
AUTH = {"authorization": "Bearer " + KEY} if KEY else {}
PROMPT = "What is a unikernel? Answer in one sentence."


def get(path, timeout=1):
    with urllib.request.urlopen(urllib.request.Request(BASE + path, headers=AUTH), timeout=timeout) as r:
        return r.status, r.read()


def stream(t0):
    body = json.dumps({"stream": True, "max_tokens": 48, "temperature": 0,
                       "messages": [{"role": "user", "content": PROMPT}]}).encode()
    req = urllib.request.Request(BASE + "/v1/chat/completions", body, {"content-type": "application/json", **AUTH})
    first = None; text = ""
    with urllib.request.urlopen(req, timeout=300) as res:
        for raw in res:
            line = raw.decode().strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                return first, time.time() - t0, text
            for c in json.loads(data).get("choices", []):
                piece = c.get("delta", {}).get("content")
                if piece:
                    first = first or time.time() - t0
                    text += piece
    raise AssertionError("stream ended without [DONE]")


def boot(image):
    subprocess.run(["docker", "rm", "-f", NAME], capture_output=True)
    env = dict(os.environ, LLMOS_QEMU_NAME=NAME)
    t0 = time.time()
    vm = subprocess.Popen([ROOT + "/scripts/run-usb.sh", image], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    seen = {}; log = bytearray()

    def console():
        line = b""
        for b in iter(lambda: vm.stdout.read(1), b""):
            seen.setdefault("serial", time.time() - t0)
            log.extend(b); line += b
            if b == b"\n":
                if b"LLMOS listening" in line:
                    seen.setdefault("listening", time.time() - t0)
                line = b""
    threading.Thread(target=console, daemon=True).start()
    r = {}
    try:
        deadline = t0 + 300
        while time.time() < deadline and "healthz" not in r:
            try:
                if get("/healthz")[0] == 200:
                    r["healthz"] = time.time() - t0
            except Exception:
                time.sleep(0.1)
        while time.time() < deadline and "ready" not in r:
            try:
                if json.loads(get("/v1/llmos/status")[1]).get("engine", {}).get("status") == "ready":
                    r["ready"] = time.time() - t0
                    break
            except urllib.error.HTTPError as e:
                if e.code == 401:
                    sys.exit("401: give API_KEY= the key the image was made with (scripts/mkusb.sh API_KEY=)")
            except Exception:
                pass
            time.sleep(0.1)
        if "ready" in r:
            r["first_token"], r["done"], r["text"] = stream(t0)
    finally:
        subprocess.run(["docker", "rm", "-f", NAME], capture_output=True)
        vm.kill()
    r.update({k: v for k, v in seen.items()})
    with open(os.path.join(ROOT, "build/usb/last-serial.log"), "wb") as f:
        f.write(log)
    return r


def main():
    image = sys.argv[1] if len(sys.argv) > 1 else "build/usb/llmos-usb.iso"
    boots = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    keys = ["serial", "listening", "healthz", "ready", "first_token", "done"]
    rows = []
    for i in range(boots):
        r = boot(image); rows.append(r)
        print(f"boot {i + 1}: " + "  ".join(f"{k}={r[k]:.2f}" for k in keys if k in r), flush=True)
        print("  answer:", repr(r.get("text", ""))[:200], flush=True)
    for k in keys:
        v = [r[k] for r in rows if k in r]
        if v:
            print(f"{k:12} median {statistics.median(v):.2f}  min {min(v):.2f}  max {max(v):.2f}  n={len(v)}")
    sys.exit(0 if all("done" in r for r in rows) else 1)


if __name__ == "__main__":
    main()
