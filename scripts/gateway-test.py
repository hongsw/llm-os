#!/usr/bin/env python3
"""gateway-test.py <upstream-url> <model> [boots] [extra kernel arguments...]

Boots the image in gateway mode with scripts/run.sh and no data volume, and as
soon as the console says the server is listening sends one streaming request
from the host. Prints, for every boot, seconds since QEMU was started:

  listening   "LLMOS listening" seen on the serial console
  first_token first non-empty delta received by the host-side client
  done        "data: [DONE]" received

plus the guest's own uptime at "listening", and the time to first token of the
same request sent straight to the upstream, for comparison. <upstream-url> is
what the guest dials; with QEMU user networking the host is 10.0.2.2. The same
environment variables as run.sh apply (MEM, SMP, HTTP_PORT, KERNEL, ...).
Standard library only; needs to run on the KVM host. Exit status 0 only if every
boot answered with a complete stream.

LLMOS_RUN picks the boot script (default scripts/run.sh; scripts/run-riscv64.sh
for the riscv64 image) and BOOT_TIMEOUT the seconds to wait for "listening"
(default 90; TCG boots are slower).
"""
import json, os, re, statistics, subprocess, sys, threading, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = os.environ.get("HTTP_PORT", "18080")
NAME = "llmos-qemu-gateway-test"
RUN = os.environ.get("LLMOS_RUN", ROOT + "/scripts/run.sh")
BOOT_TIMEOUT = float(os.environ.get("BOOT_TIMEOUT", "90"))
PROMPT = "What is a unikernel? Answer in one sentence."


def stream(base, model, t0):
    """One streaming chat request. Returns (first token, done, chunks, text), times since t0."""
    body = json.dumps({"model": model, "stream": True, "max_tokens": 48, "temperature": 0,
                       "messages": [{"role": "user", "content": PROMPT}]}).encode()
    req = urllib.request.Request(base + "/chat/completions", body, {"content-type": "application/json"})
    first = None; text = ""; chunks = 0
    with urllib.request.urlopen(req, timeout=60) as res:
        assert res.headers["content-type"].startswith("text/event-stream"), res.headers["content-type"]
        for raw in res:
            line = raw.decode().strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                return first, time.time() - t0, chunks, text
            j = json.loads(data)
            assert "error" not in j, j
            for c in j.get("choices", []):
                piece = c["delta"].get("content")
                if piece:
                    chunks += 1
                    first = first or time.time() - t0
                    text += piece
    raise AssertionError("stream ended without [DONE]")


def boot(upstream, model, extra):
    env = dict(os.environ, NO_KEY="1", MODEL_IMG="", LLMOS_QEMU_NAME=NAME)
    t0 = time.time()
    vm = subprocess.Popen([RUN, "llmos.upstream=" + upstream, "llmos.upstream_model=" + model, *extra],
                          env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = []; up = threading.Event(); seen = {}

    def console():
        for raw in vm.stdout:
            line = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", raw.decode(errors="replace")).strip()
            log.append("%8.3f %s" % (time.time() - t0, line))
            m = re.search(r"LLMOS listening\s+port=\d+\s+uptime=(\S+)", line)
            if m:
                seen.update(listening=time.time() - t0, uptime=m.group(1))
                up.set()
        up.set()

    threading.Thread(target=console, daemon=True).start()
    try:
        up.wait(BOOT_TIMEOUT)
        if not seen:
            print("\n".join(log[-40:]))
            raise SystemExit("the guest never started listening")
        first, done, chunks, text = stream(f"http://127.0.0.1:{PORT}/v1", model, t0)
        return seen["listening"], seen["uptime"], first, done, chunks, text
    finally:
        # A host QEMU goes with its process, the container one by name.
        vm.terminate()
        subprocess.run(["docker", "kill", NAME], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        vm.wait()
        os.makedirs(ROOT + "/build/logs", exist_ok=True)
        with open(ROOT + "/build/logs/gateway-test.log", "a") as f:
            f.write("\n".join(log) + "\n\n")


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    upstream, model = sys.argv[1:3]
    boots = int(sys.argv[3]) if len(sys.argv) > 3 else 1
    direct = upstream.replace("10.0.2.2", "127.0.0.1")
    rows = []
    for i in range(boots):
        l, uptime, first, done, chunks, text = boot(upstream, model, sys.argv[4:])
        rows.append((l, float(uptime), first, done, first - l))
        print(f"boot {i + 1}: listening {l:.2f} s (guest uptime {uptime}), first_token {first:.2f} s, "
              f"done {done:.2f} s, {chunks} chunks: {text.strip()[:70]!r}", flush=True)
        assert chunks > 1, "expected a stream of several chunks"
    for name, col in zip(("listening", "guest uptime", "first_token", "done", "first_token - listening"), zip(*rows)):
        print(f"{name:24} median {statistics.median(col):.2f}  min {min(col):.2f}  max {max(col):.2f}")
    ttft = [stream(direct, model, time.time())[0] for _ in range(boots)]
    print(f"{'direct to upstream':24} median {statistics.median(ttft):.2f}  min {min(ttft):.2f}  max {max(ttft):.2f}")


if __name__ == "__main__":
    main()
