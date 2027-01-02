#!/usr/bin/env python3
"""guarded_run_test.py: every stop of guarded-run.py, with made-up readings of
the machine (files in place of /proc and the cgroup, scripts in place of nvidia-smi
and systemd-run, a socket in place of Docker's) and real processes. What only
Linux has (threads' CPUs, affinity) is tested there with the real /proc, and a
real cgroup where `systemd-run --user` works. Runs in under a minute."""
import http.server, importlib.util, json, os, signal, socketserver, subprocess, sys, tempfile, threading, time, unittest
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
GUARD = os.path.join(HERE, "guarded-run.py")
_spec = importlib.util.spec_from_file_location("guard", GUARD)
guard = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(guard)
LINUX = guard.LINUX
CPUS = ",".join(map(str, sorted(os.sched_getaffinity(0))[:2])) if hasattr(os, "sched_getaffinity") else "0,1"
# Leaves a grandchild whose parent is gone, and one that will not hear SIGTERM.
FAMILY = "(sleep 300 & echo $! >> pids) ; sh -c 'trap \"\" TERM; echo $$ >> pids; while :; do sleep 0.2; done' & echo $$ >> pids; wait"


def alive(pid):
    r = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True)
    return bool(r.stdout.strip()) and not r.stdout.strip().startswith("Z")


# One program each for all: macOS looks at every new one before its first run,
# which can take longer than the guard waits. Files next to the link change them.
TOOLS = tempfile.TemporaryDirectory(prefix="guard-tools-")
SMI, SYSTEMD = TOOLS.name + "/nvidia-smi", TOOLS.name + "/systemd-run"
for _path, _text in ((SMI, """#!/bin/sh
case "$*" in *compute-apps*) cat "$0.apps" ;; *) . "$0.say" ;; esac
"""), (SYSTEMD, """#!/bin/sh
# As systemd-run --scope: makes the cgroup, then becomes the command.
D=$(dirname "$0"); swap=0
for a; do case $a in --unit=*) unit=${a#--unit=} ;; MemoryMax=*) max=${a#MemoryMax=} ;; esac; done
[ ! -f "$0.say" ] || . "$0.say"
mkdir -p "$D/cg/user/$unit" "$D/pids/$$"
echo "$max" > "$D/cg/user/$unit/memory.max"
[ -z "$swap" ] || echo "$swap" > "$D/cg/user/$unit/memory.swap.max"
echo "0::/user/$unit" > "$D/pids/$$/new" && mv "$D/pids/$$/new" "$D/pids/$$/cgroup"
while [ "$1" != -- ]; do shift; done; shift
exec "$@"
""")):
    with open(_path, "w") as _f:
        _f.write(_text)
    os.chmod(_path, 0o755)


class Docker(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    """Answers the one question the guard asks."""
    daemon_threads = True
    names, status = ["gitlab-runner", "runner-images-cache", "postgres"], 200

    class RequestHandlerClass(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            s = self.server
            data = json.dumps([{"Names": ["/" + n]} for n in s.names] if self.path == "/containers/json" else {"message": "no"}).encode()
            self.send_response(s.status)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def address_string(self): return "unix"
        def log_message(self, *a): pass

    def __init__(self, path):
        super().__init__(path, self.RequestHandlerClass)
        threading.Thread(target=self.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True).start()


class Machine:
    """A quiet machine; a test makes it busy."""

    def __init__(self):
        self.dir = tempfile.TemporaryDirectory(prefix="guard-")
        d = self.dir.name
        self.work, self.proc, self.smi = d + "/work", d + "/proc", d + "/nvidia-smi"
        os.makedirs(self.work)
        self.systemd, self.busy, self.began = d + "/systemd-run", {}, time.monotonic()
        os.symlink(SMI, self.smi)
        os.symlink(SYSTEMD, self.systemd)
        self.apps("")
        self.docker = Docker(d + "/docker.sock")
        os.makedirs(self.proc + "/pressure")
        self.load(1.5), self.memory(20), self.psi("memory", 0.0, 0.0), self.psi("io", 0.0, 0.0), self.cpu(0), self.gpu("20000")

    def write(self, name, text):  # never half a file
        with open(f"{self.proc}/{name}.new", "w") as f:
            f.write(text)
        os.replace(f"{self.proc}/{name}.new", f"{self.proc}/{name}")

    def load(self, x): self.write("loadavg", f"{x} 1.00 1.00 1/500 1234\n")
    def memory(self, gib): self.write("meminfo", f"MemTotal: 32000000 kB\nMemAvailable:   {int(gib * (1 << 20))} kB\n")
    def psi(self, kind, some, full):
        self.write("pressure/" + kind, f"some avg10={some} avg60=0.00 avg300=0.00 total=1\nfull avg10={full} avg60=0.00 avg300=0.00 total=1\n")
    def cpu(self, seconds, first=None):
        """Busy seconds of every CPU, or another number for the first."""
        t = [seconds if first is None or i else first for i in range(len(CPUS.split(",")))]
        self.write("stat", "cpu  0 0 0 0 0 0 0 0 0 0\n" + "".join(
            f"cpu{c} {int(x * 100)} 0 0 999 0 0 0 0 0 0\n" for c, x in zip(CPUS.split(","), t)))
    def others(self, share, first=None):
        """From now on others use this share of every CPU (or of the first)."""
        def work():
            t0 = time.monotonic()
            while os.path.exists(self.proc):
                t = time.monotonic() - t0
                try:
                    self.cpu(t * share, None if first is None else t * first)
                except OSError:
                    return
                time.sleep(0.02)
        threading.Thread(target=work, daemon=True).start()
    def apps(self, text):
        with open(self.smi + ".new2", "w") as f:
            f.write(text)
        os.replace(self.smi + ".new2", self.smi + ".apps")
    def scope(self, say):
        with open(self.systemd + ".say", "w") as f:
            f.write(say + "\n")
    def gpu(self, say):
        with open(self.smi + ".new", "w") as f:
            f.write(f"{say if ' ' in say else 'echo ' + say}\n")
        os.replace(self.smi + ".new", self.smi + ".say")

    def start(self, *options, command=FAMILY):
        self.guard = subprocess.Popen(
            [sys.executable, GUARD, "--work", self.work, "--cpus", CPUS, "--mem-max-gib", "2", "--allow-root-disk",
             "--disk-free-min-gib", "0", "--proc", self.proc, "--nvidia-smi", self.smi, "--docker-socket", self.dir.name + "/docker.sock",
             "--systemd-run", self.systemd, "--proc-cgroup", self.dir.name + "/pids", "--cgroup-root", self.dir.name + "/cg", "--on-github", "--interval", "0.2", "--disk-every", "0.2",
             "--grace", "1", "--silence-max", "40", "--foreign-window", "1", *options, "--", "sh", "-c", command],
            cwd=self.work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        return self.guard

    def pids(self, n=3):
        for _ in range(400):  # a busy laptop takes its time
            try:
                with open(self.work + "/pids") as f:
                    p = [int(x) for x in f.read().split()]
                if len(p) == n:
                    return p
            except FileNotFoundError:
                pass
            time.sleep(0.1)
        self.guard.kill()
        raise AssertionError("the command did not start: " + self.guard.communicate()[0])


class GuardTest(unittest.TestCase):
    def finish(self, p):
        out, _ = p.communicate(timeout=90)
        try:
            return p.returncode, json.loads(out.splitlines()[-1])
        except (IndexError, ValueError):
            self.fail(f"no report: {out}")

    def stops(self, kind, change, *options, words=""):
        m = Machine()
        p = m.start(*options)
        pids = m.pids()
        time.sleep(0.7)
        self.assertIsNone(p.poll(), "stopped on a quiet machine")
        change(m)
        code, rep = self.finish(p)
        self.assertEqual((code, rep["outcome"], rep["stop"]), (75, "stopped", kind), rep)
        self.assertIn(words, rep["words"])
        self.assertEqual(rep["left_processes"], [])
        self.assertEqual([x for x in pids if alive(x)], [])

    def refuses(self, kind, change, *options, words=""):
        m = Machine()
        change(m)
        code, rep = self.finish(m.start(*options))
        self.assertEqual((code, rep["outcome"], rep["stop"]), (75, "not started", kind), rep)
        self.assertIn(words, rep["words"])
        self.assertFalse(os.path.exists(m.work + "/pids"), "the command ran")

    # limits, while running
    def test_load(self): self.stops("load", lambda m: m.load(10.0))
    def test_memory(self): self.stops("memory", lambda m: m.memory(8))
    def test_psi_memory(self): self.stops("psi", lambda m: m.psi("memory", 1.0, 0.0), words="memory")
    def test_psi_io(self): self.stops("psi", lambda m: m.psi("io", 50.0, 10.0), words="I/O")
    def test_gpu(self): self.stops("gpu", lambda m: m.gpu("1023"), "--gpu")
    def test_disk(self):
        self.stops("disk", lambda m: subprocess.run(["dd", "if=/dev/urandom", f"of={m.work}/big", "bs=1048576", "count=12"],
                                                    check=True, capture_output=True), "--disk-max-gib", "0.01")
    def test_disk_of_the_machine(self): self.refuses("disk", lambda m: None, "--disk-free-min-gib", "1e9")
    def test_time(self): self.stops("time", lambda m: None, "--time-max-min", "0.04")
    def test_stop_file(self): self.stops("asked", lambda m: open(m.work + "/STOP", "w").close())

    def test_own_memory(self):
        m = Machine()
        p = m.start("--mem-max-gib", "0.1", command=f"exec {sys.executable} -c 'x = b\"x\" * (200 << 20); import time; time.sleep(60)'")
        code, rep = self.finish(p)
        self.assertEqual((code, rep["stop"]), (75, "own"), rep)

    def test_another_job(self):
        name = f"guard-test-job-{os.getpid()}"
        other = []
        try:
            self.stops("busy", lambda m: other.append(subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", name])),
                       "--busy", f"[t]ime.sleep.60. {name}", words="another job")
            self.assertIsNone(other[0].poll(), "somebody else's process was ended")
        finally:
            other and other[0].kill()

    # jobs that go first: nothing is started, and a run ends at once
    def other(self, *args, options=(), words="", found=True):
        """With a process of somebody else that has these arguments."""
        made = []

        def appear(m):
            made.append(subprocess.Popen(args, stdout=subprocess.DEVNULL))
            time.sleep(0.3)
        try:
            if found:
                self.refuses("busy", appear, *options, words=words)
                made.pop().kill()
                self.stops("busy", appear, *options, words=words)
            else:
                m = Machine()
                appear(m)
                code, rep = self.finish(m.start(*options, command="sleep 1"))
                self.assertEqual((code, rep["outcome"]), (0, "done"), rep)
            self.assertIsNone(made[0].poll(), "somebody else's process was ended")
        finally:
            for p in made:
                p.kill()

    SLEEP = "import time; time.sleep(60)"

    def test_research(self):
        with tempfile.TemporaryDirectory() as d:
            with open(d + "/m4.py", "w") as f:
                f.write(self.SLEEP)
            self.other(sys.executable, "-u", d + "/m4.py", "--seed", "1", words="research runs")

    def test_research_rule(self):
        for args, yes in ((["python3", "m4.py"], 1), (["/usr/bin/python3.14", "-u", "/mnt/x/m4.py", "--a"], 1), (["python", "-m", "torch.distributed.run", "m4.py"], 1),
                          (["python3", "train.py"], 0), (["python3"], 0), (["vim", "m4.py"], 0), (["python3", "/x/m4.pyc"], 0), (["python3", "xm4.py"], 0),
                          (["bash", "-c", "python3 m4.py"], 0)):
            self.assertEqual(bool(guard.research(args)), bool(yes), args)

    def test_python_is_not_research(self): self.other(sys.executable, "-c", self.SLEEP, "train.py", found=False)

    def test_gitlab_job(self):
        for name in ("runner-t1abcd-project-42-concurrent-0-0123456789abcdef-build", "runner-t1abcd-project-42-concurrent-3-0123456789abcdef-predefined",
                     "runner-t1abcd-project-42-concurrent-0-0123456789abcdef-postgres-0"):
            self.refuses("busy", lambda m: setattr(m.docker, "names", ["gitlab-runner", name]), words="GitLab")
        self.stops("busy", lambda m: setattr(m.docker, "names", [name]), words="GitLab")

    def test_docker_silent(self): self.refuses("watch", lambda m: os.remove(m.dir.name + "/docker.sock"))
    def test_docker_forbidden(self): self.refuses("watch", lambda m: setattr(m.docker, "status", 403), words="403")
    def test_docker_lost(self): self.stops("watch", lambda m: os.remove(m.dir.name + "/docker.sock"))

    def test_gpu_used(self):
        self.refuses("busy", lambda m: m.apps("1, python3\n"), "--gpu", words="compute on the GPU")
        self.stops("busy", lambda m: m.apps("1, [Not Found]\n"), "--gpu", words="compute on the GPU")

    def test_gpu_used_does_not_matter_without_it(self):
        m = Machine()
        m.apps("1, python3\n")
        self.assertEqual(self.finish(m.start(command="sleep 0.5"))[0], 0)

    def test_gpu_used_by_us(self):
        m = Machine()
        code, rep = self.finish(m.start("--gpu", command=f"echo $$, llama-server > {m.smi}.apps; sleep 1.5"))
        self.assertEqual((code, rep["outcome"]), (0, "done"), rep)

    def test_gpu_list_nonsense(self): self.refuses("watch", lambda m: m.apps("No devices\n"), "--gpu")

    def test_gpu_server_rule(self):
        for args, yes in ((["sglang::scheduler"], 1), (["sglang::scheduler_TP0"], 1), (["python3", "-m", "sglang.launch_server"], 1), (["/usr/local/bin/ollama", "runner", "--model"], 1),
                          (["python3", "-m", "vllm.entrypoints.openai.api_server"], 1), (["python3", "/opt/bin/vllm", "serve"], 1), (["VLLM::EngineCore"], 1),
                          (["ollama", "serve"], 0), (["tail", "vllm.log"], 0), (["python3", "x.py"], 0)):
            self.assertEqual(guard.serves_gpu(args), bool(yes), args)

    def test_gpu_server(self): self.other("bash", "-c", "exec -a sglang::scheduler sleep 60", options=("--gpu",), words="GPU server")

    # CPUs, each by itself
    def test_one_cpu_used(self):  # 40 and 0: 20 % as a mean over both
        self.stops("busy", lambda m: m.others(0, 0.4), words=f"of CPU {CPUS.split(',')[0]} ")
        self.refuses("busy", lambda m: m.others(0, 0.4), words="others use")

    def test_all_cpus_used_a_little(self):
        m = Machine()
        m.others(0.15)
        code, rep = self.finish(m.start(command="sleep 2.5"))
        self.assertEqual((code, rep["outcome"]), (0, "done"), rep)
        self.assertGreater(rep["max"]["foreign_cpu_percent"], 8)

    def test_foreign_rule(self):
        f = guard.Foreign({0, 1}, 10)
        for _ in range(4):
            f.add(2, {0: 2, 1: 0}, {0: 2.0}, 2.0)
        self.assertFalse(f.full())
        f.add(2, {0: 2, 1: 1}, {0: 2.0}, 2.0)
        self.assertTrue(f.full())
        self.assertEqual(f.percent(), {0: 0, 1: 10})
        for _ in range(5):  # the first five leave the window
            f.add(2, {0: 1, 1: 1}, {0: 1.0}, 1.0)
        self.assertEqual(f.percent(), {0: 0, 1: 50})
        g = guard.Foreign({0, 1}, 10)  # ours ran on 1, and was put down to 0
        g.add(10, {0: 0, 1: 10}, {0: 10.0}, 10.0)
        self.assertEqual(g.percent(), {0: 0, 1: 0})

    def real(self, command, *options, other=None, window="3"):
        """With the real /proc/stat and threads."""
        m = Machine()
        os.remove(m.proc + "/stat")
        os.symlink("/proc/stat", m.proc + "/stat")
        q = other and subprocess.Popen([sys.executable, "-c", other], cwd=m.work)
        try:
            return self.finish(m.start("--foreign-window", window, *options, command=command))
        finally:
            q and q.kill()

    @unittest.skipUnless(LINUX, "needs /proc")
    def test_our_own_load_is_ours(self):
        """Three busy threads that are moved about, and many short processes."""
        hop = ("import os, threading, time, random\ncpus = list(os.sched_getaffinity(0)); end = time.time() + 8\n"
               "def go():\n while time.time() < end:\n  os.sched_setaffinity(0, {random.choice(cpus)}); t = time.time() + random.uniform(0.02, 0.3)\n"
               "  while time.time() < t: pass\nfor _ in range(2): os.fork()\ngo()")
        seen = []
        for _ in range(3):  # somebody else may really be there
            code, rep = self.real(f"echo '{hop}' > hop.py; (while :; do /bin/true; done) & {sys.executable} hop.py; kill %1 2>/dev/null; kill $!; true")
            seen.append(rep)
            if rep["outcome"] == "done":
                break
        self.assertEqual(rep["outcome"], "done", seen)
        self.assertGreater(rep["max"]["own_cpus"], 1.5)

    @unittest.skipUnless(LINUX, "needs /proc")
    def test_a_real_other_is_seen_beside_our_load(self):
        last = CPUS.split(",")[-1]
        other = (f"import os, time\nwhile not os.path.exists('begun'): time.sleep(0.05)\nos.sched_setaffinity(0, {{{last}}})\nwhile True:\n t = time.time()\n while time.time() < t + 0.05: pass\n time.sleep(0.05)")
        code, rep = self.real("touch begun; while :; do :; done", "--foreign-cpu-max", "25", other=other)
        self.assertEqual((code, rep["outcome"], rep["stop"]), (75, "stopped", "busy"), rep)
        self.assertIn(f"of CPU {last}", rep["words"])

    # limits, read back before anything runs
    def limit(self, say, kind, words): self.refuses(kind, lambda m: m.scope(say), "--gate-max", "2", words=words)
    def test_limit_missing(self): self.limit("max=max", "escape", "memory.max")
    def test_limit_other(self): self.limit("max=4294967296", "escape", "memory.max")
    def test_limit_swap(self): self.limit("swap=max", "escape", "memory.swap.max")
    def test_limit_unreadable(self): self.limit("swap=", "watch", "FileNotFound")
    def test_no_scope(self): self.limit("unit=session.scope", "watch", "not in llmos-guard")
    def test_no_systemd(self): self.limit("exit 1", "watch", "ended with 1")

    def test_limit_changed(self):
        def change(m):
            for base, _, names in os.walk(m.dir.name + "/cg"):
                if "memory.max" in names:
                    with open(base + "/memory.max", "w") as f:
                        f.write("max\n")
        self.stops("escape", change, words="memory.max")

    def test_real_cgroup(self):
        if not LINUX or subprocess.run(["systemd-run", "--user", "--scope", "-q", "true"], capture_output=True).returncode:
            self.skipTest("no systemd-run --user here")
        m = Machine()
        p = m.start("--proc-cgroup", "/proc", "--cgroup-root", "/sys/fs/cgroup", "--systemd-run", "systemd-run",
                    command="cd /sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup) && cat memory.max memory.swap.max > $HOME/../limits; sleep 1")
        code, rep = self.finish(p)
        self.assertEqual((code, rep["outcome"]), (0, "done"), rep)
        with open(m.work + "/limits") as f:
            self.assertEqual(f.read().split(), [str(2 << 30), "0"])

    # affinity
    def test_affinity_rule(self):
        self.assertEqual(guard.cpu_list("0-1,4,6-7,10"), {0, 1, 4, 6, 7, 10})
        with tempfile.TemporaryDirectory() as d:
            def put(tid, text):
                os.makedirs(f"{d}/7/task/{tid}", exist_ok=True)
                with open(f"{d}/7/task/{tid}/status", "w") as f:
                    f.write(text)
            put(7, "Name:\tx\nCpus_allowed:\t1\nCpus_allowed_list:\t0-1\n")
            guard.check_cpus(d, 7, {0, 1, 4})
            put(8, "Cpus_allowed_list:\t0-2\n")  # one thread of it
            with self.assertRaises(guard.Stop):
                guard.check_cpus(d, 7, {0, 1, 4})
            put(8, "nothing\n")
            with self.assertRaises(AttributeError):
                guard.check_cpus(d, 7, {0, 1, 4})

    @unittest.skipUnless(LINUX and len(os.sched_getaffinity(0)) > 2 if LINUX else False, "needs Linux and a third CPU")
    def test_affinity_left(self):
        far = sorted(os.sched_getaffinity(0))[2]
        m = Machine()
        code, rep = self.finish(m.start(command=f"{sys.executable} -c 'import os, time; time.sleep(1); os.sched_setaffinity(0, {{{far}}}); time.sleep(60)'"))
        self.assertEqual((code, rep["stop"]), (75, "escape"), rep)
        self.assertIn(f"may run on CPUs {far}", rep["words"])

    @unittest.skipUnless(LINUX, "needs /proc")
    def test_affinity_given(self):
        m = Machine()
        self.assertEqual(self.finish(m.start(command="grep Cpus_allowed_list /proc/self/status > cpus; sleep 0.5"))[0], 0)
        with open(m.work + "/cpus") as f:
            self.assertEqual(guard.cpu_list(f.read().split()[1]), set(map(int, CPUS.split(","))))

    # the same, before the start
    def test_refuses_load(self): self.refuses("load", lambda m: m.load(12))
    def test_refuses_memory(self): self.refuses("memory", lambda m: m.memory(7.9))
    def test_refuses_gpu(self): self.refuses("gpu", lambda m: m.gpu("4095"), "--gpu")
    def test_refuses_stop_file(self): self.refuses("asked", lambda m: open(m.work + "/STOP", "w").close())
    def test_refuses_blind(self): self.refuses("watch", lambda m: os.remove(m.proc + "/pressure/io"))

    def test_refuses_port(self):
        import socket
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            s.listen()
            self.refuses("busy", lambda m: None, "--port", str(s.getsockname()[1]))

    def test_refuses_root_disk(self):
        m = Machine()
        with tempfile.TemporaryDirectory(dir=os.path.expanduser("~")) as d:
            if os.stat(d).st_dev != os.stat("/").st_dev:
                self.skipTest("home is not on the disk of /")
            r = subprocess.run([sys.executable, GUARD, "--work", d, "--cpus", CPUS, "--mem-max-gib", "1", "--", "true"], capture_output=True, text=True)
            self.assertEqual(r.returncode, 2)
            self.assertIn("on the disk of /", r.stderr)
        del m

    # the watch itself fails
    def test_reading_gone(self): self.stops("watch", lambda m: os.remove(m.proc + "/pressure/memory"))
    def test_reading_nonsense(self): self.stops("watch", lambda m: m.write("meminfo", "nothing here\n"))
    def test_gpu_reading_fails(self): self.stops("watch", lambda m: m.gpu("echo lost; exit 9"), "--gpu")
    def test_gpu_reading_hangs(self): self.stops("watch", lambda m: m.gpu("exec sleep 30"), "--gpu", "--silence-max", "20", words="Timeout")
    def test_monitor_silent(self):
        smi = []

        def hang(m):
            smi.append(m)
            m.gpu(f"echo $$ > {m.work}/smi; exec sleep 30")
        self.stops("watch", hang, "--gpu", "--silence-max", "2", words="no word")
        with open(smi[0].work + "/smi") as f:
            self.assertFalse(alive(int(f.read())), "a hung nvidia-smi stayed")

    def test_monitor_killed(self):
        m = Machine()
        p = m.start()
        pids = m.pids()
        for _ in range(100):  # it starts after the command
            r = subprocess.run(["pgrep", "-P", str(p.pid)], capture_output=True, text=True)
            watcher = [int(x) for x in r.stdout.split() if int(x) not in pids]
            if watcher:
                break
            time.sleep(0.1)
        # On Linux the orphan `sleep` belongs to the supervisor too: it is in pids.
        self.assertEqual(len(watcher), 1, r.stdout)
        os.kill(watcher[0], signal.SIGKILL)
        code, rep = self.finish(p)
        self.assertEqual((code, rep["stop"]), (75, "watch"), rep)
        self.assertEqual([x for x in pids if alive(x)], [])

    def test_supervisor_killed(self):
        m = Machine()
        p = m.start()
        pids = m.pids()
        time.sleep(0.8)
        p.kill()
        p.wait()
        for _ in range(100):
            if not any(map(alive, pids)):
                break
            time.sleep(0.1)
        self.assertEqual([x for x in pids if alive(x)], [])

    def test_signal(self):
        m = Machine()
        p = m.start()
        pids = m.pids()
        p.send_signal(signal.SIGTERM)
        code, rep = self.finish(p)
        self.assertEqual((code, rep["stop"], rep["words"]), (75, "asked", "SIGTERM"))
        self.assertEqual([x for x in pids if alive(x)], [])

    # the end of the command itself
    def test_done(self):
        m = Machine()
        code, rep = self.finish(m.start(command="sleep 0.5; echo $HOME $TMPDIR > where"))
        self.assertEqual((code, rep["outcome"]), (0, "done"), rep)
        with open(m.work + "/where") as f:
            home, tmp = f.read().split()
        work = os.path.realpath(m.work)
        self.assertEqual((home, tmp), (work + "/home", work + "/tmp"))

    def test_failed(self):
        m = Machine()
        code, rep = self.finish(m.start(command="exit 3"))
        self.assertEqual((code, rep["outcome"]), (3, "failed"), rep)

    def test_done_but_left_something(self):
        m = Machine()
        code, rep = self.finish(m.start(command="sleep 300 & echo $! > pids; sleep 0.8"))
        self.assertEqual((code, rep["left_processes"]), (0, []), rep)
        self.assertFalse(alive(m.pids(1)[0]))

    def test_two_at_once(self):
        m = Machine()
        p = m.start()
        m.pids()
        r = m.start()
        self.assertIn("another guarded run", r.communicate(timeout=20)[0])
        self.assertNotEqual(r.returncode, 0)
        p.send_signal(signal.SIGINT)
        self.finish(p)


def main():
    """The tests wait more than they work: run them side by side."""
    first = Machine()  # kept: its directory goes with it
    for tool in (first.smi, first.systemd):
        subprocess.run([tool, "--", "true"], capture_output=True, timeout=60)
    names = sys.argv[1:]
    names = names or unittest.defaultTestLoader.getTestCaseNames(GuardTest)

    def one(name):
        r = unittest.TestResult()
        GuardTest(name).run(r)
        return name, r

    # These make a process every guard runs from, or look at the real CPUs:
    # nothing else meanwhile.
    alone = [n for n in names if n in ("test_research", "test_gpu_server", "test_our_own_load_is_ours", "test_a_real_other_is_seen_beside_our_load")]
    done = list(map(one, alone))
    with ThreadPoolExecutor(8) as ex:
        done += ex.map(one, [n for n in names if n not in alone])
    bad = 0
    for name, r in done:
        for _, text in r.failures + r.errors:
            bad += 1
            print(f"FAIL {name}\n{text}")
    skipped = [f"{name}: {why}" for name, r in done for _, why in r.skipped]
    print(*skipped, f"{len(done)} tests, {bad} failed, {len(skipped)} skipped", sep="\n")
    bad += len(skipped) if os.environ.get("GUARD_TEST_ALL") else 0  # CI can run them all
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
