#!/usr/bin/env python3
"""nerves-boot-test.py [disk.img] [boots]   (default build/nerves/disk.img, 1)

Boots the Nerves firmware image (docs/base-nerves.md) under QEMU/KVM with the
model volume as a second virtio disk and measures, in seconds since QEMU was
started (same clock as scripts/kernel-compare.sh and usb-boot-test.py):

  grub         "Booting partition A" on the serial console (firmware + GRUB)
  kernel       the kernel's "Run /sbin/init" line
  fw           "[llmos_fw]" (Nerves apps up, llm-os about to start)
  listening    "LLMOS listening"
  healthz      first 200 from /healthz, polled from the host every 100 ms
  ready        "LLMOS model_ready"
  first_token  "LLMOS first_token" of the built-in selftest (41-token prompt)
  selftest     "LLMOS selftest done"
  chat         one streamed request after the selftest: first token, done,
               and whether the answer contains the expected word

Memory, as in kernel-compare.sh: the last "LLMOS mem" line before
"selftest done": used = MemTotal-MemFree, nonreclaim = MemTotal-MemAvailable.
qemu_rss is the peak RSS of the host QEMU process (sampled every 0.2 s).

The firmware must be built with LLMOS_CMDLINE="llmos.selftest=1
llmos.memlog=500 llmos.api_key_auto=0", which nerves/run.sh does not do by
itself (the last word: this test has no key). The disk image is opened with snapshot=on, so every boot sees the same disk. Environment: MEM (2G),
SMP (2), HTTP_PORT (18391), MODEL_IMG (build/model.raw). Run on the KVM host.
"""
import json, os, re, statistics, subprocess, sys, threading, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = os.environ.get("HTTP_PORT", "18391")
BASE = "http://127.0.0.1:" + PORT
NAME = "llmos-qemu-nerves-test"
QUESTION = os.environ.get("QUESTION", "What is the capital of France? Answer with one word.")
EXPECT = os.environ.get("EXPECT", "Paris")
# The app pads the key ("LLMOS selftest     done"), so these are regexes.
MARKS = {k: re.compile(v) for k, v in {
    "grub": rb"Booting partition A", "kernel": rb"Run /sbin/init", "fw": rb"\[llmos_fw\] uptime",
    "listening": rb"LLMOS listening", "ready": rb"LLMOS model_ready",
    "first_token": rb"LLMOS first_token", "selftest": rb"LLMOS selftest\s+done"}.items()}


def get(path, timeout=1):
    with urllib.request.urlopen(BASE + path, timeout=timeout) as r:
        return r.status, r.read()


def chat(t0):
    body = json.dumps({"stream": True, "max_tokens": 16, "temperature": 0,
                       "messages": [{"role": "user", "content": QUESTION}]}).encode()
    req = urllib.request.Request(BASE + "/v1/chat/completions", body, {"content-type": "application/json"})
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


def qemu_cmd(disk):
    mem = os.environ.get("MEM", "2G"); smp = os.environ.get("SMP", "2")
    model = os.environ.get("MODEL_IMG", "build/model.raw")
    q = ["qemu-system-x86_64", "-machine", "q35,accel=kvm", "-cpu", "host", "-smp", smp, "-m", mem,
         "-nographic", "-no-reboot",
         "-drive", f"if=none,id=d0,format=raw,file={disk},snapshot=on", "-device", "virtio-blk-pci,drive=d0",
         "-drive", f"if=none,id=d1,format=raw,file={model},readonly=on", "-device", "virtio-blk-pci,drive=d1",
         "-netdev", f"user,id=n0,hostfwd=tcp:127.0.0.1:{PORT}-:8080", "-device", "virtio-net-pci,netdev=n0"]
    return ["docker", "run", "--rm", "-i", "--name", NAME, "--device", "/dev/kvm", "--network", "host",
            "-v", f"{ROOT}:{ROOT}", "-w", ROOT, "llmos-qemu"] + q


def qemu_rss():
    out = subprocess.run(["ps", "-eo", "rss=,args="], capture_output=True, text=True).stdout
    best = 0  # the QEMU process itself, not the docker client that names it
    for line in out.splitlines():
        rss, _, args = line.strip().partition(" ")
        if args.startswith(("qemu-system", "/usr/bin/qemu-system")) and f"hostfwd=tcp:127.0.0.1:{PORT}-" in args:
            best = max(best, int(rss))
    return best


def boot(disk, i):
    subprocess.run(["docker", "rm", "-f", NAME], capture_output=True)
    t0 = time.time()
    vm = subprocess.Popen(qemu_cmd(disk), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    seen = {}; log = bytearray(); lines = []; peak = [0]; stop = threading.Event()

    def console():
        line = b""
        for b in iter(lambda: vm.stdout.read(1), b""):
            log.extend(f"{time.time() - t0:8.3f} ".encode() if line == b"" else b""); log.extend(b)
            line += b
            if b == b"\n":
                for k, m in MARKS.items():
                    if m.search(line):
                        seen.setdefault(k, time.time() - t0)
                lines.append(line.decode(errors="replace")); line = b""

    def sampler():
        while not stop.is_set():
            peak[0] = max(peak[0], qemu_rss()); time.sleep(0.2)

    threading.Thread(target=console, daemon=True).start()
    threading.Thread(target=sampler, daemon=True).start()
    r = {}
    try:
        deadline = t0 + float(os.environ.get("TIMEOUT", "240"))
        while time.time() < deadline and "healthz" not in r:
            try:
                if get("/healthz")[0] == 200:
                    r["healthz"] = time.time() - t0
            except Exception:
                time.sleep(0.1)
        while time.time() < deadline and "selftest" not in seen:
            time.sleep(0.1)
        if "selftest" in seen:
            r["chat_first"], r["chat_done"], r["text"] = chat(t0)
    finally:
        stop.set()
        subprocess.run(["docker", "rm", "-f", NAME], capture_output=True)
        vm.kill()
    r.update(seen)
    mem = None
    for line in lines:
        if re.search(r"LLMOS selftest\s+done", line):
            break
        if "LLMOS mem" in line:
            mem = line
    if mem:
        kv = dict(re.findall(r"(\w+)=(\d+)", mem))
        r["used_mb"] = (int(kv["MemTotal"]) - int(kv["MemFree"])) // 1024
        r["nonreclaim_mb"] = (int(kv["MemTotal"]) - int(kv["MemAvailable"])) // 1024
    r["qemu_rss_mb"] = peak[0] // 1024
    os.makedirs(os.path.join(ROOT, "build/logs"), exist_ok=True)
    with open(os.path.join(ROOT, f"build/logs/nerves-{os.environ.get('MEM', '2G')}-{i}.log"), "wb") as f:
        f.write(log)
    return r


def main():
    disk = sys.argv[1] if len(sys.argv) > 1 else "build/nerves/disk.img"
    boots = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    keys = ["grub", "kernel", "fw", "listening", "healthz", "ready", "first_token", "selftest",
            "chat_first", "chat_done"]
    rows = []
    for i in range(1, boots + 1):
        r = boot(disk, i); rows.append(r)
        ok = EXPECT.lower() in r.get("text", "").lower()
        print(f"boot {i}: " + "  ".join(f"{k}={r[k]:.2f}" for k in keys if k in r)
              + f"  used_mb={r.get('used_mb', '-')} nonreclaim_mb={r.get('nonreclaim_mb', '-')}"
              + f" qemu_rss_mb={r['qemu_rss_mb']} correct={ok} answer={r.get('text', '')!r}", flush=True)
    for k in keys + ["used_mb", "nonreclaim_mb", "qemu_rss_mb"]:
        v = [r[k] for r in rows if k in r]
        if v:
            print(f"{k:12} median {statistics.median(v):.2f}  min {min(v):.2f}  max {max(v):.2f}  n={len(v)}")
    sys.exit(0 if all("chat_done" in r for r in rows) else 1)


if __name__ == "__main__":
    main()
