#!/usr/bin/env python3
"""measure-bundle.py core|gpu|check --out DIR [options]

Puts all that docs/gates/m4-tool-change-yes.md measures with into one
directory, so that the machine that measures builds nothing, pulls no image
and needs no Docker:

  core   kernel, the two initramfs, the model volume of the 0.5B, QEMU with its
         libraries, the scripts. Needs Docker once, for QEMU (an x86-64 Linux
         host, or CI).
  gpu    llama.cpp's server for CUDA out of its published image, read from the
         registry without Docker, and the 3B model. Python only.
  check  compares every file with its checksum, no faster than --mib-s and
         waiting for the disk no more than --disk-share percent of the time.

Every download is pinned by its SHA-256. SHA256SUMS lists all files.
"""
import argparse, hashlib, io, json, os, re, shutil, subprocess, sys, tarfile, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# ghcr.io/ggml-org/llama.cpp:server-cuda-b13409 (linux/amd64): build 13409 with
# CUDA 12.8, as in the earlier 3B measurements.
REPO = "ggml-org/llama.cpp"
IMAGE = "sha256:8f47fcb079ce26df43f39f93408eadb15ec1ce2cb5941b5755dd2de588ebc3aa"
GGUF = ("https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/7dabda4d13d513e3e842b20f0d435c732f172cbe/qwen2.5-3b-instruct-q4_k_m.gguf",
        "626b4a6678b86442240e33df819e00132d3ba7dddfe1cdc4fbb18e0a9615c62d")
# What llama-server and its CUDA backend load. The driver's own libraries
# (libcuda.so.1 and what it opens) are the machine's.
LIBS = re.compile(r"(^|/)(ld-linux-x86-64|libc|libm|libdl|libpthread|librt|libgcc_s|libstdc\+\+|libgomp|libssl|libcrypto|libz|libzstd|"
                  r"libcudart|libcublas|libcublasLt|libnccl)\.so(\.[0-9.]+)?$")

QEMU = """#!/bin/sh
# QEMU of this bundle with its own libraries. LLMOS_SNAPSHOT=1: disks stay as
# they are, writes go to a file in TMPDIR that is gone with the process.
D=$(cd "$(dirname "$0")/.." && pwd)/qemu
exec "$D/lib/ld-linux-x86-64.so.2" --argv0 qemu-system-x86_64 --library-path "$D/lib" "$D/qemu-system-x86_64" -L "$D/share" "$@" ${LLMOS_SNAPSHOT:+-snapshot}
"""
LLAMA = """#!/bin/sh
# llama.cpp's server of this bundle. LLMOS_CUDA_DRIVER: a directory with the
# machine's libcuda.so.1 and its companions (scripts/measure-yes.sh makes it).
D=$(cd "$(dirname "$0")/.." && pwd)/llama
cd "$D"
exec "$D/ld-linux-x86-64.so.2" --argv0 llama-server --library-path "$D:$D/lib${LLMOS_CUDA_DRIVER:+:$LLMOS_CUDA_DRIVER}" "$D/llama-server" "$@"
"""


def script(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, 0o755)


def put(src, dst):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copyfile(src, dst)


def core(a):
    repo = os.path.join(a.out, "repo")
    for name, initramfs in (("before", a.before), ("after", a.after)):
        put(initramfs, f"{repo}/build/{name}/initramfs.cpio.gz")
        put(a.kernel, f"{repo}/build/{name}/asterinas/aster-nix-osdk-bin")
    put(a.model_raw, f"{repo}/build/model.raw")
    for p in ("scripts", "docs/gates/m4-tool-change-yes/phrases.json", "docs/gates/m4-tool-change-unseen/phrases.json"):
        src = os.path.join(ROOT, p)
        if os.path.isdir(src):
            shutil.copytree(src, f"{repo}/{p}", dirs_exist_ok=True, ignore=shutil.ignore_patterns("__pycache__"))
        else:
            put(src, f"{repo}/{p}")
    qemu = os.path.join(a.out, "qemu")
    os.makedirs(qemu, exist_ok=True)
    subprocess.run(["docker", "build", "-q", "-t", "llmos-qemu", "-f", f"{ROOT}/builder/qemu.Dockerfile", f"{ROOT}/builder"], check=True)
    subprocess.run(["docker", "run", "--rm", "-v", f"{os.path.abspath(qemu)}:/out", "llmos-qemu", "sh", "-ec", f"""
        cp -L /usr/bin/qemu-system-x86_64 /out/
        mkdir -p /out/lib /out/share
        ldd /usr/bin/qemu-system-x86_64 | grep -o '/[^ ]*' | while read -r f; do cp -L "$f" /out/lib/; done
        cp -L /lib64/ld-linux-x86-64.so.2 /out/lib/
        for d in /usr/share/seabios /usr/share/qemu; do (cd "$d" && for f in *.bin *.rom; do [ ! -f "$f" ] || cp -L "$f" /out/share/; done); done
        dpkg-query -W qemu-system-x86 > /out/VERSION
        chown -R {os.getuid()}:{os.getgid()} /out"""], check=True)
    script(f"{a.out}/bin/qemu-system-x86_64", QEMU)


# --------------------------------------------------------------------- gpu

class Hashed(io.RawIOBase):
    """A download that is checked once it was read to its end."""

    def __init__(self, url, want, headers=None):
        self.r = urllib.request.urlopen(urllib.request.Request(url, headers=headers or {}), timeout=60)
        self.h, self.want, self.size = hashlib.sha256(), want, 0

    def readable(self):
        return True

    def readinto(self, b):
        data = self.r.read(len(b))
        self.h.update(data)
        self.size += len(data)
        b[:len(data)] = data
        return len(data)

    def finish(self):
        while self.read(1 << 20):
            pass
        if self.h.hexdigest() != self.want:
            sys.exit(f"wrong checksum: {self.h.hexdigest()}, not {self.want}")


def registry(kind, digest, headers):
    with urllib.request.urlopen(urllib.request.Request(f"https://ghcr.io/v2/{REPO}/{kind}/{digest}", headers=headers), timeout=60) as r:
        data = r.read()
    if "sha256:" + hashlib.sha256(data).hexdigest() != digest:
        sys.exit(f"wrong checksum for {digest}")
    return json.loads(data)


def gpu(a):
    with urllib.request.urlopen(f"https://ghcr.io/token?scope=repository:{REPO}:pull", timeout=60) as r:
        headers = {"Authorization": "Bearer " + json.load(r)["token"]}
    manifest = registry("manifests", IMAGE, {**headers, "Accept": "application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"})
    out, links = os.path.join(a.out, "llama"), {}
    os.makedirs(out + "/lib", exist_ok=True)
    got = 0
    for layer in manifest["layers"]:
        src = Hashed(f"https://ghcr.io/v2/{REPO}/blobs/{layer['digest']}", layer["digest"].split(":")[1], headers)
        with tarfile.open(fileobj=io.BufferedReader(src, 1 << 20), mode="r|gz") as tar:
            for m in tar:
                name = m.name.lstrip("./")
                mine = (name.startswith("app/") and (re.search(r"\.so(\.|$)", name) or name == "app/llama-server")) or LIBS.search(name)
                if not mine:
                    continue
                to = out + ("/" if name.startswith("app/") else "/lib/") + os.path.basename(name)
                if m.issym() or m.islnk():
                    links[to] = os.path.basename(m.linkname)
                elif m.isfile():
                    with open(to, "wb") as f:
                        shutil.copyfileobj(tar.extractfile(m), f, 1 << 20)
                    os.chmod(to, 0o755)
                    links.pop(to, None)
        src.finish()
        got += src.size
    for to, target in links.items():  # relative, within one directory
        if not os.path.lexists(to) and os.path.basename(to) != target:
            os.symlink(target, to)
    # The server looks for its backends next to its executable: the loader.
    shutil.move(out + "/lib/ld-linux-x86-64.so.2", out + "/ld-linux-x86-64.so.2") if os.path.isfile(out + "/lib/ld-linux-x86-64.so.2") else None
    script(f"{a.out}/bin/llama-server", LLAMA)
    print(f"llama.cpp: {got >> 20} MiB read")
    if not a.no_model:
        to = f"{a.out}/models/{GGUF[0].rsplit('/', 1)[1]}"
        os.makedirs(os.path.dirname(to), exist_ok=True)
        src = Hashed(*GGUF)
        with open(to, "wb") as f:
            shutil.copyfileobj(src, f, 1 << 20)
        src.finish()


# ------------------------------------------------------------------- sums

def digest(path, mib_s=0, share=100):
    h, t, n, waited = hashlib.sha256(), time.monotonic(), 0, 0.0
    with open(path, "rb") as f:
        while True:
            before = time.monotonic()
            b = f.read(1 << 20)
            waited += time.monotonic() - before
            if not b:
                break
            h.update(b)
            n += 1
            due = max(n / mib_s if mib_s else 0, waited * 100 / share)
            if (ahead := due - (time.monotonic() - t)) > 0.005:
                time.sleep(ahead)
    return h.hexdigest()


def files(top):
    for base, dirs, names in os.walk(top):
        dirs.sort()
        for name in sorted(names):
            p = os.path.join(base, name)
            if not os.path.islink(p) and os.path.relpath(p, top) != "SHA256SUMS":
                yield os.path.relpath(p, top)


def write_sums(top):
    total = 0
    with open(f"{top}/SHA256SUMS", "w") as f:
        for p in files(top):
            f.write(f"{digest(os.path.join(top, p))}  {p}\n")
            total += os.path.getsize(os.path.join(top, p))
    print(f"{top}: {total / (1 << 20):.0f} MiB")


def check(a):
    with open(f"{a.out}/SHA256SUMS") as f:
        want = dict(reversed(line.rstrip("\n").split("  ", 1)) for line in f)
    want_all, skip = set(want), tuple(a.skip or ())
    want = {p: h for p, h in want.items() if not p.startswith(skip)} if skip else want
    bad = [p for p, h in want.items() if not os.path.isfile(f"{a.out}/{p}") or digest(f"{a.out}/{p}", a.mib_s, a.disk_share) != h]
    extra = {p for p in files(a.out) if not p.startswith("repo/build/logs/")} - want_all
    if bad or extra:
        sys.exit(f"not as packed: {bad[:5]} {sorted(extra)[:5]}")
    print(f"{len(want)} files as packed")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("what", choices=["core", "gpu", "check"])
    p.add_argument("--out", required=True)
    for name in ("before", "after", "kernel", "model-raw"):
        p.add_argument("--" + name, help="core: the file")
    p.add_argument("--no-model", action="store_true", help="gpu: without the 3B model")
    p.add_argument("--mib-s", type=float, default=0, help="check: read no faster than this")
    p.add_argument("--disk-share", type=float, default=100, help="check: percent of the time")
    p.add_argument("--skip", action="append", metavar="PREFIX", help="check: leave these out")
    a = p.parse_args()
    if a.what == "check":
        return check(a)
    if a.what == "core" and not all((a.before, a.after, a.kernel, a.model_raw)):
        p.error("core needs --before, --after, --kernel and --model-raw")
    os.makedirs(a.out, exist_ok=True)
    {"core": core, "gpu": gpu}[a.what](a)
    write_sums(a.out)


if __name__ == "__main__":
    main()
