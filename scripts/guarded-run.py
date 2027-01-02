#!/usr/bin/env python3
"""guarded-run.py --work DIR --cpus 0,1,4,6,7,10 [limits] -- command...

Runs one command on a machine other people use, and stops it when the machine
needs the room. Made for the measurement of docs/gates/m4-tool-change-yes.md;
knows nothing about it.

The command runs in its own session, on the given CPUs only, with a memory
limit, and with HOME, TMPDIR and the caches inside --work. Every --interval
seconds a monitor reads the machine and this command's processes. It stops the
command at the first of:

  load      1-minute load average >= --load-max
  memory    MemAvailable <= --mem-available-min-gib
  psi       memory "some" avg10 >= --psi-mem-max, I/O "full" avg10 >= --psi-io-max
  gpu       (--gpu) free memory of the GPU < --gpu-free-min-gib; before the
            start < --gpu-start-min-gib
  disk      --work holds more than --disk-max-gib, or its disk has less than
            --disk-free-min-gib left
  own       this command's processes use more than --mem-max-gib
  busy      a process that matches --busy (a CI job by default), or others use
            more than --foreign-cpu-max percent of the given CPUs (10 s mean)
  asked     a file named STOP in --work, or SIGTERM, SIGINT, SIGHUP
  time      --time-max-min
  watch     any reading that fails, is not understood or takes too long, and
            the end of the monitor itself

The same is checked once before the start; then nothing is started at all.
Only processes this command started are ended: SIGTERM, 10 seconds, SIGKILL.
Two processes watch each other. The supervisor owns the command and stops it
when the monitor says so, is silent or is gone; the monitor does it when the
supervisor is gone.

Exit status: the command's own; 75 stopped or not started; 70 a process or a
port was left at the end. The last line, and --report, is JSON with the reason
and the highest values seen. Python's standard library only.
"""
import argparse, collections, ctypes, fcntl, glob, json, os, re, select, shutil, signal, socket, subprocess, sys, time, uuid

LINUX = sys.platform.startswith("linux")
GIB = 1 << 30
MARK = "LLMOS_GUARD_ID"
STOPPED, LEFT = 75, 70


class Stop(Exception):
    """A limit was reached: (kind, words)."""


# --------------------------------------------------------------- processes

def processes():
    """pid -> (ppid, start, cpu seconds, resident bytes, process group). Start tells a process
    from a later one with the same pid."""
    out = {}
    if LINUX:
        tick, page = os.sysconf("SC_CLK_TCK"), os.sysconf("SC_PAGE_SIZE")
        for d in os.listdir("/proc"):
            if d.isdigit():
                try:
                    with open(f"/proc/{d}/stat") as f:
                        s = f.read().rsplit(")", 1)[1].split()
                except (FileNotFoundError, ProcessLookupError):
                    continue
                if s[0] not in "ZX":
                    out[int(d)] = (int(s[1]), s[19], (int(s[11]) + int(s[12])) / tick, int(s[21]) * page, int(s[2]))
        return out
    r = subprocess.run(["ps", "-axo", "pid=,ppid=,pgid=,stat=,time=,rss=,lstart="], capture_output=True, text=True, timeout=10, check=True)
    for line in r.stdout.splitlines():
        pid, ppid, pgid, stat, cpu, rss, start = line.split(None, 6)
        if not stat.startswith("Z"):
            sec = 0.0
            for part in cpu.split(":"):
                sec = sec * 60 + float(part)
            out[int(pid)] = (int(ppid), start, sec, int(rss) * 1024, int(pgid))
    return out


def command_lines():
    if LINUX:
        for d in os.listdir("/proc"):
            if d.isdigit():
                try:
                    with open(f"/proc/{d}/cmdline", "rb") as f:
                        yield int(d), f.read().replace(b"\0", b" ").decode(errors="replace").strip()
                except (FileNotFoundError, ProcessLookupError):
                    pass
        return
    r = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True, timeout=10, check=True)
    for line in r.stdout.splitlines():
        pid, _, cmd = line.strip().partition(" ")
        yield int(pid), cmd


def marked(run_id):
    """Processes that carry this run's mark, also ones that left the tree."""
    if not LINUX:
        return set()
    found = set()
    for d in os.listdir("/proc"):
        if d.isdigit():
            try:
                with open(f"/proc/{d}/environ", "rb") as f:
                    if f"{MARK}={run_id}".encode() in f.read().split(b"\0"):
                        found.add(int(d))
            except OSError:  # gone, or somebody else's
                pass
    return found


class Tree:
    """The command and everything it started. Once seen, a process stays known
    after its parent is gone."""

    def __init__(self, root, run_id):
        self.root, self.run_id, self.known, self.cpu = root, run_id, {}, {}
        p = processes()
        if root in p:
            self.known[root] = p[root][1]

    def alive(self):
        p = processes()
        ours = {pid for pid, start in self.known.items() if pid in p and p[pid][1] == start}
        ours |= {pid for pid in marked(self.run_id) if pid in p}
        # Its process group: the number is not given out again while one is left.
        ours |= {pid for pid, v in p.items() if v[4] == self.root and self.known}
        grew = True
        while grew:
            new = {pid for pid, v in p.items() if v[0] in ours} - ours
            grew = bool(new)
            ours |= new
        ours -= {os.getpid()}
        self.known = {pid: p[pid][1] for pid in ours}
        return {pid: p[pid] for pid in ours}

    def spent(self, now):
        """CPU seconds used since the last call."""
        used = sum(v[2] - self.cpu.get((pid, v[1]), 0.0) for pid, v in now.items())
        self.cpu = {(pid, v[1]): v[2] for pid, v in now.items()}
        return used

    def end(self, grace):
        for sig, wait in ((signal.SIGTERM, grace), (signal.SIGKILL, 10)):
            until = time.monotonic() + wait
            sent = set()
            while True:
                left = self.alive()
                if not left:
                    return []
                for pid in left.keys() - sent:
                    try:
                        os.kill(pid, sig)
                    except ProcessLookupError:
                        pass
                    sent.add(pid)
                if time.monotonic() > until:
                    break
                reap()
                time.sleep(0.1)
        return sorted(self.alive())


def reap():
    """Orphans of the command come to the supervisor (subreaper)."""
    try:
        while os.waitpid(-1, os.WNOHANG)[0]:
            pass
    except ChildProcessError:
        pass


# ---------------------------------------------------------------- readings

def read(path):
    with open(path) as f:
        return f.read()


def psi(text, kind):
    return float(re.search(rf"^{kind} avg10=([0-9.]+) ", text, re.M).group(1))


def busy_seconds(proc, cpus):
    """Seconds the given CPUs did not idle since boot."""
    tick, total, seen = os.sysconf("SC_CLK_TCK"), 0, 0
    for line in read(f"{proc}/stat").splitlines():
        m = re.match(r"cpu(\d+) (.*)", line)
        if m and int(m.group(1)) in cpus:
            v = [int(x) for x in m.group(2).split()]
            total += sum(v[:3]) + sum(v[5:8])  # user nice system irq softirq steal; guest is in user
            seen += 1
    if seen != len(cpus):
        raise ValueError(f"{proc}/stat knows {seen} of the {len(cpus)} CPUs")
    return total / tick


def used_bytes(top):
    total = 0
    for base, _dirs, files in os.walk(top):
        for name in files:
            try:
                total += os.lstat(os.path.join(base, name)).st_blocks * 512
            except FileNotFoundError:
                pass
    return total


def gpu_free_gib(a):
    r = subprocess.run([a.nvidia_smi, f"--id={a.gpu_id}", "--query-gpu=memory.free", "--format=csv,noheader,nounits"],
                       capture_output=True, text=True, timeout=5, check=True)
    return float(r.stdout.strip()) / 1024


class Readings:
    def __init__(self, a):
        self.a, self.last, self.shares, self.disk = a, None, collections.deque(), (0.0, 0)

    def take(self, tree, starting):
        """One look at the machine. Raises Stop; any other exception means
        that the watch failed."""
        a, v = self.a, {}
        if os.path.exists(os.path.join(a.work, "STOP")):
            raise Stop("asked", "the file STOP is there")
        v["load1"] = float(read(f"{a.proc}/loadavg").split()[0])
        v["mem_available_gib"] = int(re.search(r"^MemAvailable:\s+(\d+) kB", read(f"{a.proc}/meminfo"), re.M).group(1)) / (1 << 20)
        v["psi_mem_some"] = psi(read(f"{a.proc}/pressure/memory"), "some")
        v["psi_io_full"] = psi(read(f"{a.proc}/pressure/io"), "full")
        if a.gpu:
            v["gpu_free_gib"] = gpu_free_gib(a)
        if time.monotonic() - self.disk[0] > a.disk_every or starting:
            self.disk = (time.monotonic(), used_bytes(a.work))
        v["work_gib"] = self.disk[1] / GIB
        fs = os.statvfs(a.work)
        v["disk_free_gib"] = fs.f_bavail * fs.f_frsize / GIB

        ours = tree.alive() if tree else {}
        v["own_processes"] = len(ours)
        v["own_rss_gib"] = sum(p[3] for p in ours.values()) / GIB
        spent = tree.spent(ours) if tree else 0.0
        now, busy = time.monotonic(), busy_seconds(a.proc, a.cpus)
        if self.last:
            t = now - self.last[0]
            v["own_cpus"] = spent / t
            self.shares.append((now, t, max(0.0, busy - self.last[1] - spent)))
            while now - self.shares[0][0] > a.foreign_window:
                self.shares.popleft()
            v["foreign_cpu_percent"] = 100 * sum(s[2] for s in self.shares) / sum(s[1] for s in self.shares) / len(a.cpus)
        self.last = (now, busy)
        mine = set(ours) | {os.getpid(), os.getppid()}
        others = [(pid, c) for pid, c in command_lines() if pid not in mine and any(re.search(b, c) for b in a.busy)]

        def over(kind, bad, words):
            if bad:
                raise Stop(kind, words)

        self.values = v
        over("load", v["load1"] >= a.load_max, f"load {v['load1']:.1f}")
        over("memory", v["mem_available_gib"] <= a.mem_available_min_gib, f"MemAvailable {v['mem_available_gib']:.1f} GiB")
        over("psi", v["psi_mem_some"] >= a.psi_mem_max, f"memory PSI some {v['psi_mem_some']} %")
        over("psi", v["psi_io_full"] >= a.psi_io_max, f"I/O PSI full {v['psi_io_full']} %")
        if a.gpu:
            least = a.gpu_start_min_gib if starting else a.gpu_free_min_gib
            over("gpu", v["gpu_free_gib"] < least, f"free GPU memory {v['gpu_free_gib']:.2f} GiB")
        over("disk", v["work_gib"] > a.disk_max_gib, f"{v['work_gib']:.1f} GiB in {a.work}")
        over("disk", v["disk_free_gib"] < a.disk_free_min_gib, f"{v['disk_free_gib']:.1f} GiB free on the disk of {a.work}")
        over("own", v["own_rss_gib"] > a.mem_max_gib, f"own processes hold {v['own_rss_gib']:.1f} GiB")
        over("busy", others, "another job runs: " + " | ".join(f"{pid} {c[:80]}" for pid, c in others[:3]))
        full = self.shares and now - self.shares[0][0] + self.shares[0][1] >= a.foreign_window * 0.8
        over("busy", full and v["foreign_cpu_percent"] > a.foreign_cpu_max,
             f"others use {v.get('foreign_cpu_percent', 0):.0f} % of the CPUs of this run")
        return v


def check_cgroup(pid, limit):
    """The memory limit is really there (cgroup v2)."""
    path = re.search(r"^0::(.*)$", read(f"/proc/{pid}/cgroup"), re.M).group(1)
    have = read(f"/sys/fs/cgroup{path}/memory.max").strip()
    if have == "max" or int(have) > limit:
        raise Stop("watch", f"the memory limit is not in force (memory.max is {have})")


# ------------------------------------------------- the monitor, a process

def monitor(a, child, run_id, out, log):
    """Writes one line per look to `out`. Ends with a line that has "stop"."""
    parent, seen = os.getppid(), Readings(a)
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, signal.SIG_IGN)  # the supervisor's to answer
    tree = Tree(child, run_id)

    def say(d):
        try:
            os.write(out, (json.dumps(d) + "\n").encode())
        except BrokenPipeError:
            pass

    end, stop = time.monotonic() + a.time_max_min * 60, None
    while stop is None:
        if os.getppid() != parent:
            break
        try:
            v = seen.take(tree, False)
            log.write(json.dumps({"t": round(time.time(), 1), **{k: round(x, 2) for k, x in v.items()}}) + "\n")
            log.flush()
            if time.monotonic() > end:
                raise Stop("time", f"{a.time_max_min} minutes are over")
            say({"values": v, "known": tree.known})
        except Stop as e:
            stop = {"stop": e.args[0], "words": e.args[1], "values": getattr(seen, "values", {}), "known": tree.known}
        except Exception as e:  # a watch that fails stops the run
            stop = {"stop": "watch", "words": f"a reading failed: {type(e).__name__}: {e}"}
        if stop is None:
            time.sleep(a.interval)
    if stop:
        say(stop)
        until = time.monotonic() + a.grace + 25  # the supervisor's turn first
        while os.getppid() == parent and time.monotonic() < until:
            time.sleep(0.2)
    # Not reached when all is well: the supervisor ends the monitor.
    tree.end(a.grace)
    os._exit(0)


# ------------------------------------------------------------ the supervisor

def environment(a, run_id):
    """Everything that is written goes below --work."""
    home, tmp = os.path.join(a.work, "home"), os.path.join(a.work, "tmp")
    env = {k: v for k, v in os.environ.items() if k in ("PATH", "LANG", "LC_ALL", "TERM", "USER", "LOGNAME", "XDG_RUNTIME_DIR",
                                                       "DBUS_SESSION_BUS_ADDRESS") or k in a.env}
    env.update({MARK: run_id, "HOME": home, "TMPDIR": tmp, "TMP": tmp, "TEMP": tmp, "XDG_CACHE_HOME": home + "/.cache",
                "XDG_CONFIG_HOME": home + "/.config", "XDG_DATA_HOME": home + "/.local/share", "XDG_STATE_HOME": home + "/.local/state",
                "CUDA_CACHE_PATH": home + "/.nv", "PYTHONDONTWRITEBYTECODE": "1"})
    os.makedirs(home, exist_ok=True)
    os.makedirs(tmp, exist_ok=True)
    return env


def port_open(port):
    with socket.socket() as s:
        s.settimeout(1)
        return s.connect_ex(("127.0.0.1", port)) == 0


def start(a, run_id):
    cmd = list(a.command)
    if a.mem_limit == "cgroup":
        cmd = ["systemd-run", "--user", "--scope", "--quiet", "--collect", f"--unit=llmos-guard-{run_id[:8]}",
               "-p", f"MemoryMax={int(a.mem_max_gib * GIB)}", "-p", "MemorySwapMax=0", "--", *cmd]
    libc = ctypes.CDLL(None) if LINUX else None
    if libc:
        libc.prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER

    def child():
        os.setsid()
        if libc:
            libc.prctl(1, signal.SIGKILL, 0, 0, 0)  # PR_SET_PDEATHSIG
            os.sched_setaffinity(0, a.cpus)

    return subprocess.Popen(cmd, env=environment(a, run_id), stdin=subprocess.DEVNULL, preexec_fn=child)


def arguments():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--work", required=True)
    p.add_argument("--cpus", required=True, type=lambda s: {int(x) for x in s.split(",")})
    p.add_argument("--mem-max-gib", type=float, required=True)
    p.add_argument("--mem-limit", choices=["cgroup", "watch"], default="cgroup",
                   help="cgroup: systemd-run --user sets the limit (default). watch: the monitor alone stops the run above it")
    p.add_argument("--disk-max-gib", type=float, default=30)
    p.add_argument("--disk-free-min-gib", type=float, default=5)
    p.add_argument("--disk-every", type=float, default=10, help="seconds between two looks at the size of --work")
    p.add_argument("--load-max", type=float, default=10)
    p.add_argument("--mem-available-min-gib", type=float, default=8)
    p.add_argument("--psi-mem-max", type=float, default=1)
    p.add_argument("--psi-io-max", type=float, default=10)
    p.add_argument("--gpu", action="store_true")
    p.add_argument("--gpu-id", default="0")
    p.add_argument("--gpu-start-min-gib", type=float, default=4)
    p.add_argument("--gpu-free-min-gib", type=float, default=1)
    p.add_argument("--busy", action="append", default=None, metavar="REGEX",
                   help=r"command line of a job that goes first; may be repeated (default: Runner\.Worker, a GitHub Actions job)")
    p.add_argument("--foreign-cpu-max", type=float, default=25)
    p.add_argument("--foreign-window", type=float, default=10)
    p.add_argument("--time-max-min", type=float, default=90)
    p.add_argument("--interval", type=float, default=2)
    p.add_argument("--silence-max", type=float, default=20, help="seconds without a word from the monitor")
    p.add_argument("--grace", type=float, default=10)
    p.add_argument("--port", type=int, action="append", default=[], help="must be free before and after")
    p.add_argument("--env", action="append", default=[], metavar="NAME", help="a variable to hand on")
    p.add_argument("--report", help="file for the last line; default guard-report.json in --work")
    p.add_argument("--allow-root-disk", action="store_true", help="--work may be on the disk of /")
    p.add_argument("--proc", default="/proc", help="for tests: where to read the machine from")
    p.add_argument("--nvidia-smi", default="nvidia-smi", help="for tests")
    p.add_argument("command", nargs=argparse.REMAINDER)
    a = p.parse_args()
    a.command = a.command[1:] if a.command[:1] == ["--"] else a.command
    a.busy = a.busy or [r"Runner\.Worker"]
    a.work = os.path.realpath(a.work)
    if not a.command:
        p.error("no command")
    if not os.path.isdir(a.work) or a.work == "/":
        p.error("--work must be a directory of its own")
    if not a.allow_root_disk and os.stat(a.work).st_dev == os.stat("/").st_dev:
        p.error("--work is on the disk of /")
    return a


def main():
    a, run_id = arguments(), uuid.uuid4().hex
    lock = open(os.path.join(a.work, "guard.lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit("another guarded run uses this --work")
    began, report = time.time(), {"outcome": "stopped", "stop": None, "words": None, "max": {}, "min": {}}

    def note(v):
        for k, x in v.items():
            d, f = ("min", min) if k in ("mem_available_gib", "gpu_free_gib", "disk_free_gib") else ("max", max)
            report[d][k] = round(f(report[d].get(k, x), x), 2)

    def finish(status):
        report.update(status=status, minutes=round((time.time() - began) / 60, 2))
        line = json.dumps(report, ensure_ascii=False)
        with open(a.report or os.path.join(a.work, "guard-report.json"), "w") as f:
            f.write(line + "\n")
        print(line, flush=True)
        sys.exit(status)

    first = Readings(a)
    try:
        for port in a.port:
            if port_open(port):
                raise Stop("busy", f"port {port} is taken")
        if a.mem_limit == "cgroup" and not shutil.which("systemd-run"):
            raise Stop("watch", "no systemd-run for the memory limit (--mem-limit watch does without)")
        note(first.take(None, True))
    except Stop as e:
        report.update(outcome="not started", stop=e.args[0], words=e.args[1])
        finish(STOPPED)
    except Exception as e:
        report.update(outcome="not started", stop="watch", words=f"a reading failed: {type(e).__name__}: {e}")
        finish(STOPPED)

    asked = []
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, lambda n, _f: asked.append(signal.Signals(n).name))
    log = open(os.path.join(a.work, "guard.jsonl"), "a")
    try:
        cmd = start(a, run_id)
    except OSError as e:
        report.update(outcome="not started", stop="watch", words=f"the command did not start: {e}")
        finish(STOPPED)
    tree = Tree(cmd.pid, run_id)
    r, w = os.pipe()
    watcher = os.fork()
    if watcher == 0:
        try:
            os.setpgid(0, 0)  # with the nvidia-smi it may be waiting for
            os.close(r)
            monitor(a, cmd.pid, run_id, w, log)
        finally:
            os._exit(1)
    os.close(w)

    stop, heard, buf, checked = None, time.monotonic(), b"", a.mem_limit != "cgroup"
    while stop is None:
        ready, _, _ = select.select([r], [], [], 0.2)
        if ready:
            data = os.read(r, 65536)
            if not data:
                stop = ("watch", "the monitor is gone")
                break
            heard, buf = time.monotonic(), buf + data
            *lines, buf = buf.split(b"\n")
            for d in map(json.loads, lines):
                note(d.get("values", {}))
                tree.known.update({int(pid): began_at for pid, began_at in d.get("known", {}).items()})
                if "stop" in d:
                    stop = (d["stop"], d["words"])
        if stop:
            break
        if asked:
            stop = ("asked", asked[0])
        elif cmd.poll() is not None:
            break
        elif time.monotonic() - heard > a.silence_max:
            stop = ("watch", f"no word from the monitor for {a.silence_max:.0f} s")
        elif not checked and time.time() - began > 3:
            try:
                check_cgroup(cmd.pid, a.mem_max_gib * GIB)
                checked = True
            except Stop as e:  # systemd-run may still be at it
                stop = e.args if time.time() - began > 10 else None
            except FileNotFoundError:
                pass  # it ended just now; the next turn sees that
            except Exception as e:
                stop = ("watch", f"the memory limit could not be read: {e}")
    status = cmd.poll()
    left = tree.end(a.grace)  # also after a good end: nothing may stay
    try:
        os.killpg(watcher, signal.SIGKILL)
        os.waitpid(watcher, 0)
    except (ProcessLookupError, PermissionError, ChildProcessError):
        pass
    cmd.poll()
    ports = [p for p in a.port if port_open(p)]
    report.update(left_processes=left, left_ports=ports)
    if stop:
        report.update(stop=stop[0], words=stop[1])
    else:
        report.update(outcome="done" if status == 0 else "failed", command_status=status)
    if left or ports:
        finish(LEFT)
    finish(STOPPED if stop else (status if 0 <= status < 256 else 1))


if __name__ == "__main__":
    main()
