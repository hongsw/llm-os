#!/usr/bin/env python3
"""guarded_run_test.py: every stop of guarded-run.py, with made-up readings of
the machine (a directory in place of /proc, a script in place of nvidia-smi)
and real processes. Runs on Linux and macOS in under a minute."""
import json, os, signal, subprocess, sys, tempfile, time, unittest
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
GUARD = os.path.join(HERE, "guarded-run.py")
CPUS = ",".join(map(str, sorted(os.sched_getaffinity(0))[:2])) if hasattr(os, "sched_getaffinity") else "0,1"
# Leaves a grandchild whose parent is gone, and one that will not hear SIGTERM.
FAMILY = "(sleep 300 & echo $! >> pids) ; sh -c 'trap \"\" TERM; echo $$ >> pids; while :; do sleep 0.2; done' & echo $$ >> pids; wait"


def alive(pid):
    r = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True)
    return bool(r.stdout.strip()) and not r.stdout.strip().startswith("Z")


# One program for all: macOS looks at every new one before its first run, which
# can take longer than the guard waits. What it says is in a file next to the link.
SMI_DIR = tempfile.TemporaryDirectory(prefix="guard-smi-")
SMI = SMI_DIR.name + "/nvidia-smi"
with open(SMI, "w") as _f:
    _f.write('#!/bin/sh\n. "$0.say"\n')
os.chmod(SMI, 0o755)


class Machine:
    """A quiet machine; a test makes it busy."""

    def __init__(self):
        self.dir = tempfile.TemporaryDirectory(prefix="guard-")
        d = self.dir.name
        self.work, self.proc, self.smi = d + "/work", d + "/proc", d + "/nvidia-smi"
        os.makedirs(self.work)
        os.symlink(SMI, self.smi)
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
    def cpu(self, seconds):
        t = int(seconds * 100)
        self.write("stat", "cpu  0 0 0 0 0 0 0 0 0 0\n" + "".join(f"cpu{c} {t} 0 0 999 0 0 0 0 0 0\n" for c in CPUS.split(",")))
    def gpu(self, say):
        with open(self.smi + ".new", "w") as f:
            f.write(f"{say if ' ' in say else 'echo ' + say}\n")
        os.replace(self.smi + ".new", self.smi + ".say")

    def start(self, *options, command=FAMILY):
        self.guard = subprocess.Popen(
            [sys.executable, GUARD, "--work", self.work, "--cpus", CPUS, "--mem-max-gib", "2", "--mem-limit", "watch", "--allow-root-disk",
             "--disk-free-min-gib", "0", "--proc", self.proc, "--nvidia-smi", self.smi, "--interval", "0.2", "--disk-every", "0.2",
             "--grace", "1", "--silence-max", "40", "--foreign-window", "1", "--busy", "no[ ]such job", *options, "--", "sh", "-c", command],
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

    def refuses(self, kind, change, *options):
        m = Machine()
        change(m)
        code, rep = self.finish(m.start(*options))
        self.assertEqual((code, rep["outcome"], rep["stop"]), (75, "not started", kind), rep)
        self.assertFalse(os.path.exists(m.work + "/pids"))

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
    def test_others_on_the_cpus(self): self.stops("busy", lambda m: m.cpu(1000), words="others use")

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
    subprocess.run([first.smi], capture_output=True, timeout=60)
    names = unittest.defaultTestLoader.getTestCaseNames(GuardTest)

    def one(name):
        r = unittest.TestResult()
        GuardTest(name).run(r)
        return name, r

    with ThreadPoolExecutor(6) as ex:
        done = list(ex.map(one, names))
    bad = 0
    for name, r in done:
        for _, text in r.failures + r.errors:
            bad += 1
            print(f"FAIL {name}\n{text}")
    print(f"{len(done)} tests, {bad} failed, {sum(len(r.skipped) for _, r in done)} skipped")
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
