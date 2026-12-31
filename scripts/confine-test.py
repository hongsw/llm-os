#!/usr/bin/env python3
"""confine-test.py [case ...]

What an exec app must not do, tried by an app of our own
(tools/confine-test/probe.c) in a VM of our own; docs/security-layers.ko.md
section 6, step 3.

  linux-min   the probe, confined, is refused everything on its list, finds no
              planted secret, and can do what it may. An app over its memory
              or its number of processes is ended or refused and nothing else
              is. A link in the place of an app's socket is not followed. Then the same probe, which asks to run unconfined,
              does not run until a person allows it on the console, and gets
              nearly everything: the tries do work. A screen app waits too,
              the admin token cannot allow it, and after /disallow and after a
              restart it is as the person left it.
  ends        no process is left behind by an app that ended, nor by one that
              ignores signals when its launcher or LlmOs.Apps is killed; and
              there is never more than one of an app.
  screen      the home screen asks about such an app, Esc leaves it, Y runs it.
  asterinas   has none of it: the app does not run, and says why.
  without-X   linux-min without one feature (landlock seccomp memory pids
              pid-ns net-ns): the same. Kernels are built the first time
              (scripts/build-linux-min.sh, minutes).

Default: all of them, WORKERS (3) at a time. Environment: BUILD=build,
PORT=18760 (three host ports a case), NAME=llmos-confine (QEMU containers),
OUT=$BUILD/confine-test. Needs Docker and the image of this branch
(scripts/build.sh initramfs, scripts/build-linux-min.sh); a case takes half a
minute with KVM or without.
"""
import concurrent.futures, http.client, json, os, re, shutil, socket, subprocess, sys, threading, time, traceback

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.abspath(os.environ.get("BUILD", os.path.join(ROOT, "build")))
OUT = os.path.abspath(os.environ.get("OUT", os.path.join(BUILD, "confine-test")))
PORT = int(os.environ.get("PORT", "18760"))
NAME = os.environ.get("NAME", "llmos-confine")
SLOW = 1 if os.access("/dev/kvm", os.W_OK) else 4
KEY = "PLANTED-api-key"
ADMIN = "PLANTED-admin-token"
WITHOUT = {
    "without-landlock": ("CONFIG_SECURITY_LANDLOCK", "landlock"),
    "without-seccomp": ("CONFIG_SECCOMP_FILTER CONFIG_SECCOMP", "seccomp"),
    "without-memory": ("CONFIG_MEMCG", "limits"),
    "without-pids": ("CONFIG_CGROUP_PIDS", "limits"),
    "without-pid-ns": ("CONFIG_PID_NS", "PID namespaces"),
    "without-net-ns": ("CONFIG_NET_NS", "network namespaces"),
}
CASES = ["linux-min", "ends", "screen", "asterinas", *WITHOUT]
# What the probe may be told "open" to when it is confined: nothing. And what
# stays "blocked" for root on this kernel: it is not there, or the probe says so.
TRIES = 33
NOT_EVEN_ROOT = {"setuid_0", "user_namespace"}


class Failed(Exception):
    pass


def check(ok, what):
    if not ok:
        raise Failed(what)


def compile_probe():
    out = os.path.join(OUT, "probe")
    subprocess.run(["docker", "run", "--rm", "-u", f"{os.getuid()}:{os.getgid()}", "-v", f"{ROOT}:{ROOT}", "-v", f"{OUT}:{OUT}",
                    "llmos-otp-cross", "clang", "--target=x86_64-alpine-linux-musl", "--sysroot=/sysroot", "-fuse-ld=lld",
                    "-O2", "-static", "-s", "-o", out, os.path.join(ROOT, "tools/confine-test/probe.c")], check=True)
    return out


def volume(case, probe, port, apps):
    src = os.path.join(OUT, case, "volume")
    shutil.rmtree(src, ignore_errors=True)
    for app, (args, extra) in apps.items():
        d = os.path.join(src, "apps", app)
        os.makedirs(os.path.join(d, "bin"))
        m = {"llmos_app": 1, "id": app, "name": f"Test {app}", "kind": "exec",
             "exec": {"path": "bin/probe", "args": [a.replace("PORT", str(port)) for a in args]}, "expose": True, **extra}
        if m["kind"] == "screen":
            del m["exec"]
            os.makedirs(os.path.join(d, "assets"))
        else:
            shutil.copy(probe, os.path.join(d, "bin/probe"))
        with open(os.path.join(d, "llmos-app.json"), "w") as f:
            json.dump(m, f)
    for path, text in {"llmos/api_key": KEY, "llmos/upstream_api_key": "PLANTED-upstream-key",
                       "llmos/setup.json": json.dumps({"lang": "en", "tz": "UTC"}),
                       "app-data/victim/diary": "PLANTED-diary", "app-data/victim/old": "x", "app-data/probe/old": "x"}.items():
        p = os.path.join(src, path)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as f:
            f.write(text)
        os.chmod(p, 0o644)
    raw = os.path.join(OUT, case, "data.raw")
    subprocess.run([os.path.join(ROOT, "scripts/mkconfig-volume.sh"), src, raw], check=True, stdout=subprocess.DEVNULL)
    return raw


class Vm:
    def __init__(self, case, n, kernel, raw, port, *args):
        self.name, self.port = f"{NAME}-{case}-{n}", port
        self.buf = b""
        self.log = open(os.path.join(OUT, case, f"serial-{n}.log"), "wb")
        env = dict(os.environ, KERNEL=kernel, BUILD=os.path.join(OUT, case), MODEL_IMG=raw, HTTP_PORT=str(port), MEM="2G",
                   LLMOS_QEMU_NAME=self.name)
        self.p = subprocess.Popen([os.path.join(ROOT, "scripts/run.sh"), "llmos.banner=off", "llmos.upstream=http://127.0.0.1:1/v1",
                                   "llmos.upstream_model=m", f"llmos.admin_token={ADMIN}", *args], env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        while b := self.p.stdout.read1(65536):
            self.buf += b
            self.log.write(b)
            self.log.flush()

    def text(self, start=0):
        return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", self.buf[start:].decode("utf-8", "replace")).replace("\r", "")

    def wait(self, pattern, timeout=20, start=0):
        end = time.time() + timeout * SLOW
        while time.time() < end and self.p.poll() is None:
            if m := re.search(pattern, self.text(start)):
                return m
            time.sleep(0.1)
        raise Failed(f"no {pattern!r} on the console; last: {self.text(start)[-1500:]}")

    def type(self, line):
        at = len(self.buf)
        self.p.stdin.write(line.encode() + b"\n")
        self.p.stdin.flush()
        return at

    def http(self, method, path, body=None, headers={}):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        c.request(method, path, body and json.dumps(body), {"authorization": "Bearer " + KEY, **headers})
        r = c.getresponse()
        text = r.read().decode("utf-8", "replace")
        c.close()
        try:
            return r.status, json.loads(text)
        except ValueError:
            return r.status, text

    def apps(self):
        return {a["id"]: a for a in self.http("GET", "/v1/llmos/apps")[1]["data"]}

    def until(self, what, f, timeout=20):
        end = time.time() + timeout * SLOW
        while time.time() < end:
            if r := f():
                return r
            time.sleep(0.3)
        raise Failed(f"never: {what}; apps: {self.apps()}")

    def stop(self):
        subprocess.run(["docker", "kill", self.name], capture_output=True)
        if self.p.poll() is None:
            self.p.kill()
        self.p.wait()
        self.log.close()


def tries(vm, app):
    vm.wait(rf"LLMOS app {app} \| PROBE done", 40)
    t = vm.text()
    said = {m[1]: (m[2], m[3]) for m in re.finditer(rf"LLMOS app {app} \| PROBE (\w+) (open|blocked) ?(.*)", t)}
    may = {m[1]: m[2] for m in re.finditer(rf"LLMOS app {app} \| PROBE_MAY (\w+) (.*)", t)}
    return said, may


class Outside:
    """Listens on the host: what comes out of the VM comes here."""

    def __init__(self, port):
        self.n = 0
        self.s = socket.create_server(("0.0.0.0", port))
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        while True:
            try:
                c, _ = self.s.accept()
            except OSError:
                return
            self.n += 1
            c.close()


ISOLATED = {"level": "isolated", "enforced": ["user", "files", "processes", "network", "limits", "syscalls"]}


def linux_min(case, probe, port):
    out = Outside(port + 1)
    raw = volume(case, probe, port + 1, {
        "probe": (["report", "PORT"], {}),
        "victim": (["report", "PORT"], {}),
        "memory": (["memory"], {}),
        "forks": (["forks"], {}),
        "linker": (["linker"], {}),
        "open": (["report", "PORT"], {"permissions": ["unconfined"]}),
        "screen": ([], {"kind": "screen", "screen": {"assets": "assets"}}),
    })
    notes = []
    vm = Vm(case, 1, "linux-min", raw, port)
    try:
        said, may = tries(vm, "probe")
        tries(vm, "victim")
        with open(os.path.join(OUT, case, "tries-confined.json"), "w") as f:
            json.dump(said, f, indent=1)
        check(len(said) == TRIES, f"{len(said)} tries, not {TRIES}")
        got = {k: v for k, v in said.items() if v[0] == "open"}
        check(not got, f"the confined app got: {got}")
        check(may == {"data": "yes", "older_data": "yes", "tmp": "yes", "api": "yes", "token": "yes"}, f"what it may do: {may}")
        check(out.n == 0, "a connection came out of the VM")
        apps = vm.apps()
        check(apps["probe"]["isolation"] == ISOLATED, f"isolation: {apps['probe']}")
        check(isinstance(apps["probe"]["rss_kb"], int), "its memory is known")
        check(vm.until("the app answers", lambda: vm.http("GET", "/apps/probe/")[0] == 200), "served")
        notes.append(f"{len(said)} tries refused")

        # Limits: the app that goes over them, and nobody else.
        m = vm.wait(r"LLMOS app forks \| PROBE_FORKS (\d+) (.*)", 40)
        check(100 <= int(m[1]) < 128, f"processes: {m[0]}")
        vm.wait(r"LLMOS app_exited +memory  exit=137", 60)
        took = [int(x) for x in re.findall(r"PROBE_MEMORY (\d+) MB", vm.text())]
        notes.append(f"ended after {max(took)} MB, refused after {m[1]} processes")
        check(max(took) < 256, f"memory: {max(took)} MB of a 2 GB machine")
        check(vm.http("GET", "/healthz")[0] == 200 and vm.apps()["probe"]["state"] == "running", "the rest goes on")

        # beam.smp would connect to its own API through the link, as local.
        vm.wait(r"PROBE_LINKER linked")
        s, body = vm.http("GET", "/apps/linker/v1/llmos/status")
        check(s == 502, f"a link for a socket: {s} {body}")

        # Nobody allowed these two.
        apps = vm.apps()
        for a in ("open", "screen"):
            check(apps[a]["state"] == "failed" and "unconfined" in apps[a]["error"], f"{a}: {apps[a]}")
            check("isolation" not in apps[a], f"{a} has an isolation")
        check("LLMOS app open |" not in vm.text(), "it ran anyway")
        grants = {(g["app"], g["permission"]): g["granted"] for g in vm.http("GET", "/v1/llmos/devices/grants")[1]["data"]}
        check(grants == {("open", "unconfined"): False, ("screen", "unconfined"): False}, f"grants: {grants}")
        give = {"app": "open", "permission": "unconfined", "granted": True}
        s, body = vm.http("POST", "/v1/llmos/devices/grants", give, {"x-llmos-admin-token": ADMIN})
        check((s, body["error"].get("code")) == (403, "console_only"), f"the admin token: {s} {body}")
        s, _ = vm.http("POST", "/v1/llmos/devices/grants", {**give, "app": "probe"}, {"x-llmos-admin-token": ADMIN})
        check(s == 403, "nor for an app that did not ask")

        at = vm.type("/allow open")
        vm.wait(r"including the microphone, the keys and your conversations", start=at)
        at = vm.type("")
        vm.wait(r"Not allowed\. The app does not run", start=at)
        check(vm.apps()["open"]["state"] == "failed", "an empty line is a no")
        vm.type("/allow open")
        at = vm.type("y")
        vm.wait(r"Allowed\.", start=at)
        said, _ = tries(vm, "open")
        with open(os.path.join(OUT, case, "tries-unconfined.json"), "w") as f:
            json.dump(said, f, indent=1)
        kept = {k for k, v in said.items() if v[0] == "blocked"} - NOT_EVEN_ROOT
        check(not kept, f"the tries do not work unconfined: { {k: said[k] for k in kept} }")
        check(out.n == 1, f"{out.n} connections came out for the one app that may")
        check(vm.apps()["open"]["isolation"] == {"level": "none", "enforced": []}, "said to be unconfined")
        for secret in (KEY, ADMIN, "PLANTED-"):
            check(secret not in vm.text(), "a secret on the console")
        notes.append(f"unconfined it gets {sum(v[0] == 'open' for v in said.values())} of {len(said)}")

        at = vm.type("/disallow open")
        vm.wait(r"Taken back", start=at)
        vm.until("it stops", lambda: vm.apps()["open"]["state"] == "failed")
        vm.type("/allow screen")
        at = vm.type("y")
        vm.wait(r"Allowed\.", start=at)
        vm.until("the screen app is there", lambda: vm.apps()["screen"]["state"] == "running")
        check(vm.apps()["screen"]["isolation"]["level"] == "none", "a screen is not confined")
    finally:
        vm.stop()

    # The next boot: as the person left it.
    vm = Vm(case, 2, "linux-min", raw, port)
    try:
        vm.until("it listens", lambda: "LLMOS listening" in vm.text(), 30)
        tries(vm, "probe")
        apps = vm.apps()
        check(apps["open"]["state"] == "failed" and apps["screen"]["state"] == "running", f"after a restart: {apps}")
        audit = [e["device_grant"] for e in vm.http("GET", "/v1/llmos/audit")[1]["data"] if e.get("change") == "device_grant"]
        check([(g["event"], g["app"], g["authorized_by"]) for g in audit] ==
              [("granted", "open", "console"), ("revoked", "open", "none"), ("granted", "screen", "console")], f"audit: {audit}")
    finally:
        vm.stop()
    return "; ".join(notes)


def ends(case, probe, port):
    """What an app leaves behind when it, its launcher or LlmOs.Apps ends."""
    raw = volume(case, probe, port + 1, {
        "orphan": (["orphan"], {}),
        "stubborn": (["stubborn"], {}),
        "watch": (["watch"], {"permissions": ["unconfined"]}),
    })
    # Kills LlmOs.Apps when the watching app asks for it. No quotes on a command line.
    path = ",".join(str(ord(c)) for c in "/tmp/kill-apps")
    kill = (f"spawn(fun()->F=fun(F)->timer:sleep(200),[exit(whereis('Elixir.LlmOs.Apps'),kill)||ok<-[file:delete([{path}])]],"
            "F(F)end,F(F)end)")
    vm = Vm(case, 1, "linux-min", raw, port, "uniapp.eval=" + kill)
    try:
        vm.wait(r"\n> ", 30)
        vm.type("/allow watch")
        at = vm.type("y")
        vm.wait(r"Allowed\.", start=at)
        m = vm.wait(r"PROBE_WATCH \d+ is gone, \d+ runs; done, never more than (\d+)", 60)
        check(m[1] == "1", f"{m[1]} of one app at a time")
        vm.until("both run again", lambda: vm.apps()["stubborn"]["state"] == "running")
        return "nothing left after an app, a launcher and LlmOs.Apps ended"
    finally:
        vm.stop()


def screen(case, probe, port):
    """The question on the home screen, answered on the keyboard of the machine."""
    raw = volume(case, probe, port + 1, {"open": (["report", "PORT"], {"permissions": ["unconfined"]})})
    vm = Vm(case, 1, "linux-min", raw, port, "vga=0x343", "llmos.ui=flutter")

    def monitor(command):
        # Ctrl-a c: from the serial line to QEMU's monitor and back.
        at = len(vm.buf)
        vm.p.stdin.write(b"\x01c" + command.encode() + b"\n")
        vm.p.stdin.flush()
        vm.wait(re.escape(command[-1]) + r"\s*\n\(qemu\) ", start=at)
        vm.p.stdin.write(b"\x01c")
        vm.p.stdin.flush()

    try:
        vm.wait(r"LLMOS ui \| .*first frame", 60)
        vm.wait(r"LLMOS ui \| .*status gateway", 30)
        check(vm.apps()["open"]["state"] == "failed", "it waits")
        time.sleep(3 * SLOW)
        for key, name in (("3", "question"), ("esc", "back"), ("3", "again")):
            monitor("sendkey " + key)
            time.sleep(1.5 * SLOW)
            monitor("screendump " + os.path.join(OUT, case, name + ".ppm"))
        ppm = {n: open(os.path.join(OUT, case, n + ".ppm"), "rb").read() for n in ("question", "back", "again")}
        check(ppm["question"] != ppm["back"], "nothing on the screen changed")
        check(vm.apps()["open"]["state"] == "failed", "Esc is not a yes")
        monitor("sendkey y")
        tries(vm, "open")
        check(vm.apps()["open"]["isolation"]["level"] == "none", "said to be unconfined")
        return f"allowed on the home screen; what it showed is in {OUT}/{case}"
    finally:
        vm.stop()


def refuses(case, probe, port, kernel, why):
    out = Outside(port + 1)
    raw = volume(case, probe, port + 1, {"probe": (["report", "PORT"], {})})
    vm = Vm(case, 1, kernel, raw, port)
    try:
        app = vm.until("the app has failed", lambda: "LLMOS app_failed" in vm.text() and vm.apps()["probe"], 40)
        check(app["state"] == "failed" and "isolation" not in app, f"{app}")
        check(why in app["error"], f"it does not say what is missing: {app['error']}")
        check("LLMOS app probe |" not in vm.text() and out.n == 0, "the app ran")
        # It can be allowed, and then says that nothing holds it.
        vm.wait(r"\n> ")
        vm.type("/allow probe")
        at = vm.type("y")
        vm.wait(r"Allowed\.", start=at)
        tries(vm, "probe")
        check(vm.apps()["probe"]["isolation"] == {"level": "none", "enforced": []}, "said to be unconfined")
        return app["error"].split(";")[0]
    finally:
        vm.stop()


def run(case, probe, port):
    t0 = time.time()
    d = os.path.join(OUT, case)
    try:
        os.makedirs(d, exist_ok=True)
        for f in ("initramfs.cpio.gz", "asterinas", "vmlinuz-min"):
            if os.path.lexists(os.path.join(d, f)):
                os.remove(os.path.join(d, f))
            src = os.path.join(BUILD, f)
            if f == "vmlinuz-min" and case in WITHOUT:
                src = os.path.join(BUILD, "linux-min", case)
            os.symlink(src, os.path.join(d, f))
        if case == "linux-min":
            note = linux_min(case, probe, port)
        elif case == "ends":
            note = ends(case, probe, port)
        elif case == "screen":
            note = screen(case, probe, port)
        elif case == "asterinas":
            note = refuses(case, probe, port, "asterinas", "limits")
        else:
            note = refuses(case, probe, port, "linux-min", WITHOUT[case][1])
        ok = True
    except Exception as e:
        ok, note = False, str(e) if isinstance(e, Failed) else traceback.format_exc()
    print(f"{'PASS' if ok else 'FAIL'}  {case}  {time.time() - t0:.0f} s  {note}", flush=True)
    return ok


def main():
    cases = sys.argv[1:] or CASES
    os.makedirs(OUT, exist_ok=True)
    probe = compile_probe()
    for c in cases:
        k = os.path.join(BUILD, "linux-min", c)
        if c in WITHOUT and not os.path.exists(k):
            print(f"building the kernel {c} ...", flush=True)
            subprocess.run([os.path.join(ROOT, "scripts/build-linux-min.sh"), BUILD], check=True, stdout=subprocess.DEVNULL,
                           env=dict(os.environ, WITHOUT=WITHOUT[c][0], OUT=k))
    with concurrent.futures.ThreadPoolExecutor(int(os.environ.get("WORKERS", "3"))) as ex:
        ok = list(ex.map(lambda c: run(c, probe, PORT + 3 * CASES.index(c)), cases))
    print(f"{sum(ok)} of {len(ok)} passed; consoles in {OUT}")
    sys.exit(0 if all(ok) else 1)


if __name__ == "__main__":
    main()
