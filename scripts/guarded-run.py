#!/usr/bin/env python3
"""guarded-run.py --work DIR --cpus 0,1,4,6,7,10 [limits] -- command...

Runs one command on a machine other people use, and stops it when the machine
needs the room. Made for the measurement of docs/gates/m4-tool-change-yes.md;
knows nothing about it.

The command runs in its own session, on the given CPUs only, in a cgroup with
a memory limit and no swap, and with HOME, TMPDIR and the caches inside --work.
It waits at a gate until the limit and the CPUs were read back and are right.
Every --interval seconds a monitor reads the machine and this command's
processes. It stops the command at the first of:

  load      1-minute load average >= --load-max
  memory    MemAvailable <= --mem-available-min-gib
  psi       memory "some" avg10 >= --psi-mem-max, I/O "full" avg10 >= --psi-io-max
  gpu       (--gpu) free memory of the GPU < --gpu-free-min-gib; before the
            start < --gpu-start-min-gib
  disk      --work holds more than --disk-max-gib, or its disk has less than
            --disk-free-min-gib left
  own       this command's processes use more than --mem-max-gib
  busy      somebody else's job is there (at once, no mean):
              a Python process with an argument m4.py (research)
              a container of a GitLab CI job (names read from the Docker socket)
              Runner.Worker (a GitHub Actions job), and every --busy
              (--gpu) a GPU compute process that is not ours, or a process of
              SGLang, vLLM or an Ollama model
            or others use more than --foreign-cpu-max percent of any one of
            the given CPUs, as a mean over --foreign-window seconds
  escape    a process of ours may run on a CPU that was not given, or is not
            in the cgroup, or the cgroup's limit changed
  asked     a file named STOP in --work, or SIGTERM, SIGINT, SIGHUP
  time      --time-max-min
  watch     any reading that fails, is not understood or takes too long, and
            the end of the monitor itself

The same is checked before the start, the CPUs for one whole window; then
nothing is started at all. Only processes this command started are ended:
SIGTERM, 10 seconds, SIGKILL. Two processes watch each other. The supervisor
owns the command and stops it when the monitor says so, is silent or is gone;
the monitor does it when the supervisor is gone.

Exit status: the command's own; 75 stopped or not started; 70 a process or a
port was left at the end. The last line, and --report, is JSON with the reason
and the highest values seen. Python's standard library only.
"""
import argparse, collections, ctypes, fcntl, http.client, json, os, re, select, signal, socket, subprocess, sys, threading, time, uuid

LINUX = sys.platform.startswith("linux")
GIB = 1 << 30
MARK = "LLMOS_GUARD_ID"
STOPPED, LEFT = 75, 70


class Stop(Exception):
    """A limit was reached: (kind, words)."""


# --------------------------------------------------------------- processes

P = collections.namedtuple("P", "ppid start cpu rss group zombie")


def processes():
    """pid -> P. `start` tells a process from a later one with the same pid;
    `cpu` also holds the seconds of the children it has waited for, so that
    the sum over a tree loses nothing when a process ends."""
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
                out[int(d)] = P(int(s[1]), s[19], sum(map(int, s[11:15])) / tick, int(s[21]) * page, int(s[2]), s[0] in "ZX")
        return out
    r = subprocess.run(["ps", "-axo", "pid=,ppid=,pgid=,stat=,time=,rss=,lstart="], capture_output=True, text=True, timeout=10, check=True)
    for line in r.stdout.splitlines():
        pid, ppid, pgid, stat, cpu, rss, start = line.split(None, 6)
        sec = 0.0
        for part in cpu.split(":"):
            sec = sec * 60 + float(part)
        out[int(pid)] = P(int(ppid), start, sec, int(rss) * 1024, int(pgid), stat.startswith("Z"))
    return out


def command_lines():
    """(pid, arguments) of every process."""
    if LINUX:
        for d in os.listdir("/proc"):
            if d.isdigit():
                try:
                    with open(f"/proc/{d}/cmdline", "rb") as f:
                        yield int(d), [x.strip() for x in f.read().decode(errors="replace").split("\0") if x.strip()]
                except (FileNotFoundError, ProcessLookupError):
                    pass
        return
    r = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True, timeout=10, check=True)
    for line in r.stdout.splitlines():
        pid, _, cmd = line.strip().partition(" ")
        yield int(pid), cmd.split()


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
        self.root, self.run_id, self.known, self.ever, self.dead = root, run_id, {}, {root}, {}
        p = processes()
        if root in p:
            self.known[root] = p[root].start

    def alive(self):
        """pid -> P of ours. Zombies go to self.dead: they still hold CPU time."""
        p = processes()
        ours = {pid for pid, start in self.known.items() if pid in p and p[pid].start == start}
        ours |= {pid for pid in marked(self.run_id) if pid in p}
        # Its process group: the number is not given out again while one is left.
        ours |= {pid for pid, v in p.items() if v.group == self.root and self.known}
        grew = True
        while grew:
            new = {pid for pid, v in p.items() if v.ppid in ours} - ours
            grew = bool(new)
            ours |= new
        ours -= {os.getpid()}
        self.known = {pid: p[pid].start for pid in ours}
        self.ever |= ours
        self.dead = {pid: p[pid] for pid in ours if p[pid].zombie}
        return {pid: p[pid] for pid in ours if not p[pid].zombie}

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
    """cpu -> seconds it did not idle since boot."""
    tick, out = os.sysconf("SC_CLK_TCK"), {}
    for line in read(f"{proc}/stat").splitlines():
        m = re.match(r"cpu(\d+) (.*)", line)
        if m and int(m.group(1)) in cpus:
            v = [int(x) for x in m.group(2).split()]
            out[int(m.group(1))] = (sum(v[:3]) + sum(v[5:8])) / tick  # user nice system irq softirq steal; guest is in user
    if set(out) != set(cpus):
        raise ValueError(f"{proc}/stat knows {sorted(out)}, not all of {sorted(cpus)}")
    return out


class OwnCpu:
    """Which of the CPUs our threads used. The kernel tells how long a thread
    ran and where it ran last, not how long it ran where: what it used since
    the last look is put down to the CPU it is on now. Looks are short, and
    Foreign does not trust the split further than the exact sum."""

    def __init__(self):
        self.last, self.used = None, collections.Counter()

    def look(self, pids):
        if not LINUX:
            return
        tick, now = os.sysconf("SC_CLK_TCK"), {}
        for pid in pids:
            try:
                for tid in os.listdir(f"/proc/{pid}/task"):
                    try:
                        s = read(f"/proc/{pid}/task/{tid}/stat").rsplit(")", 1)[1].split()
                    except (FileNotFoundError, ProcessLookupError):
                        continue
                    t = (int(s[11]) + int(s[12])) / tick
                    now[tid, s[19]] = t
                    if self.last is not None:
                        self.used[int(s[36])] += max(0.0, t - self.last.get((tid, s[19]), 0.0))
            except (FileNotFoundError, ProcessLookupError):
                continue
        self.last = now

    def take(self):
        used, self.used = self.used, collections.Counter()
        return used


class Foreign:
    """What others use of each CPU, in percent, as a mean over a window.

    busy - own is off by what OwnCpu put down to the wrong CPU. The sum over all
    CPUs is not: nothing of ours runs elsewhere. No single CPU can have more
    foreign work than there is in all, so a thread of ours that moves about
    does not look like somebody else when nobody else is there."""

    def __init__(self, cpus, window):
        self.cpus, self.window, self.looks = cpus, window, collections.deque()

    def add(self, seconds, busy, own, own_sum):
        self.looks.append((seconds, busy, own, own_sum))
        while sum(x[0] for x in self.looks) - self.looks[0][0] >= self.window:
            self.looks.popleft()

    def full(self):
        return sum(x[0] for x in self.looks) >= self.window * 0.95

    def percent(self):
        t = sum(x[0] for x in self.looks)
        every = sum(sum(x[1].values()) - x[3] for x in self.looks)
        return {c: 100 * max(0.0, min(every, sum(x[1][c] - x[2].get(c, 0.0) for x in self.looks))) / t for c in sorted(self.cpus)}


def used_bytes(top):
    total = 0
    for base, _dirs, files in os.walk(top):
        for name in files:
            try:
                total += os.lstat(os.path.join(base, name)).st_blocks * 512
            except FileNotFoundError:
                pass
    return total


def nvidia(a, *query):
    return subprocess.run([a.nvidia_smi, f"--id={a.gpu_id}", *query], capture_output=True, text=True, timeout=5, check=True).stdout


def gpu_free_gib(a):
    return float(nvidia(a, "--query-gpu=memory.free", "--format=csv,noheader,nounits").strip()) / 1024


def gpu_processes(a):
    """pid -> name of every process that computes on the GPU."""
    lines = nvidia(a, "--query-compute-apps=pid,process_name", "--format=csv,noheader").splitlines()
    return {int(x.partition(",")[0]): x.partition(",")[2].strip() for x in lines if x.strip()}


# The containers of one job of GitLab's Docker executor: -build, -predefined
# (the helper), and one per service. `gitlab-runner` itself is not one.
GITLAB_JOB = re.compile(r"/?runner-.+-project-\d+-concurrent-\d+(-.*)?")


class DockerSocket(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(5)
        self.sock.connect(self.host)


def container_names(path):
    """Names of the running containers. Only ever asks: one GET."""
    c = DockerSocket("localhost")
    c.host = path
    try:
        c.request("GET", "/containers/json", headers={"Host": "docker"})
        r = c.getresponse()
        data = json.loads(r.read())
        if r.status != 200:
            raise ValueError(f"the Docker socket says {r.status}")
        return [name for x in data for name in x["Names"]]
    finally:
        c.close()


def research(args):
    """python ... m4.py ..."""
    return re.fullmatch(r"python[0-9.]*t?", os.path.basename(args[0]), re.I) and any(re.search(r"(^|[/=])m4\.py$", x) for x in args[1:])


def serves_gpu(args):
    """SGLang, vLLM, or Ollama with a model loaded (`ollama serve` alone is not)."""
    if any(re.fullmatch(r"sglang::.*|sglang\.launch_server|vllm::.*|vllm(\.entrypoints\..*)?|ollama_llama_server", os.path.basename(x), re.I) for x in args[:4]):
        return True
    return os.path.basename(args[0]) == "ollama" and args[1:2] == ["runner"]


class Readings:
    def __init__(self, a, guard, scope=None):
        """guard: the processes of the guard itself, whose CPU time is ours too."""
        self.a, self.guard, self.scope, self.disk, self.values = a, guard, scope, (0.0, 0), {}
        self.own, self.foreign, self.last = OwnCpu(), Foreign(a.cpus, a.foreign_window), None

    def between(self, tree):
        """Between two looks: where our threads are."""
        self.own.look([*self.guard, *(tree.known if tree else ())])

    def take(self, tree, starting):
        """One look at the machine. Raises Stop; any other exception means
        that the watch failed."""
        a, v = self.a, {}

        def over(kind, bad, words):
            if bad:
                raise Stop(kind, words)

        self.values = v
        over("asked", os.path.exists(os.path.join(a.work, "STOP")), "the file STOP is there")

        # Somebody else's job first: that one does not wait for anything.
        on_gpu = gpu_processes(a) if a.gpu else {}  # before the tree: what is ours there is in the tree
        ours = tree.alive() if tree else {}
        mine = (tree.ever if tree else set()) | set(self.guard)
        for pid, args in command_lines():
            if args and pid not in mine:
                line = " ".join(args)
                over("busy", research(args), f"research runs: {pid} {line[:120]}")
                over("busy", any(re.search(b, line) for b in a.busy), f"another job runs: {pid} {line[:120]}")
                over("busy", a.gpu and serves_gpu(args), f"a GPU server runs: {pid} {line[:120]}")
        others = {pid: name for pid, name in on_gpu.items() if pid not in mine}
        over("busy", others, f"others compute on the GPU: {others}")
        jobs = [n for n in container_names(a.docker_socket) if GITLAB_JOB.fullmatch(n)]
        over("busy", jobs, f"a GitLab job runs: {jobs[:3]}")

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
        v["own_processes"] = len(ours)
        v["own_rss_gib"] = sum(p.rss for p in ours.values()) / GIB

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
        self.escaped(tree, ours)
        self.cpus(tree, ours, v)
        return v

    def escaped(self, tree, ours):
        """Every process of ours is on the given CPUs and in the cgroup."""
        a = self.a
        if self.scope:
            check_limit(a, self.scope)
        for pid in ours:
            try:
                check_cpus("/proc", pid, a.cpus) if LINUX else None
                if self.scope and a.proc_cgroup == "/proc" and not (where := cgroup_of(a, pid)).startswith(self.scope):
                    raise Stop("escape", f"process {pid} is in {where}, not in {self.scope}")
            except (FileNotFoundError, ProcessLookupError):
                if pid in tree.alive():
                    raise

    def cpus(self, tree, ours, v):
        a, p = self.a, processes()
        total = sum(p[pid].cpu for pid in {*self.guard, *ours, *(tree.dead if tree else ())} if pid in p)
        self.own.look([*self.guard, *ours])
        now, busy = time.monotonic(), busy_seconds(a.proc, a.cpus)
        own = self.own.take()
        if self.last:
            t, was, had = self.last
            self.foreign.add(now - t, {c: busy[c] - was[c] for c in busy}, own, total - had)
            v["own_cpus"] = (total - had) / (now - t)
            share = self.foreign.percent()
            if self.foreign.full():
                top = max(share, key=share.get)
                v["foreign_cpu_percent"] = share[top]
                if share[top] > a.foreign_cpu_max:
                    raise Stop("busy", f"others use {share[top]:.0f} % of CPU {top} (by CPU: " +
                               ", ".join(f"{c}: {x:.0f}" for c, x in share.items()) + ")")
        self.last = (now, busy, total)


# ------------------------------------------------------ the limits, read back

def cgroup_of(a, pid):
    return re.search(r"^0::(/.*)$", read(f"{a.proc_cgroup}/{pid}/cgroup"), re.M).group(1)


def check_limit(a, scope):
    for name, want in (("memory.max", a.mem_max), ("memory.swap.max", 0)):
        have = read(f"{a.cgroup_root}{scope}/{name}").strip()
        if have != str(want):
            raise Stop("escape", f"{name} of {scope} is {have}, not {want}")


def cpu_list(text):
    out = set()
    for part in text.split(","):
        first, _, last = part.partition("-")
        out |= set(range(int(first), int(last or first) + 1))
    return out


def check_cpus(proc, pid, cpus):
    """Cpus_allowed_list of every thread is within the given CPUs."""
    for tid in os.listdir(f"{proc}/{pid}/task"):
        try:
            text = re.search(r"^Cpus_allowed_list:\s*(\S+)$", read(f"{proc}/{pid}/task/{tid}/status"), re.M).group(1)
        except (FileNotFoundError, ProcessLookupError):
            continue  # this thread is gone
        if not cpu_list(text) <= set(cpus):
            raise Stop("escape", f"process {pid} (thread {tid}) may run on CPUs {text}")


# ------------------------------------------------- the monitor, a process

def monitor(a, child, run_id, scope, out, log):
    """Writes one line per look to `out`. Ends with a line that has "stop"."""
    parent = os.getppid()
    seen = Readings(a, [parent, os.getpid()], scope)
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
            stop = {"stop": e.args[0], "words": e.args[1], "values": seen.values, "known": tree.known}
        except Exception as e:  # a watch that fails stops the run
            stop = {"stop": "watch", "words": f"a reading failed: {type(e).__name__}: {e}"}
        for _ in range(4):
            if stop is None:
                time.sleep(a.interval / 4)
                seen.between(tree)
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


def pin(cpus):
    """This process and all it starts from now on."""
    if LINUX:
        os.sched_setaffinity(0, cpus)


def prctl(option, value):
    if LINUX:
        ctypes.CDLL(None).prctl(option, value, 0, 0, 0)


def gate(parent, command):
    """In the cgroup, in place of the command: waits for the word of the
    supervisor, then becomes the command."""
    prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG, kept over exec
    if os.getppid() != int(parent) or sys.stdin.readline() != "go\n":
        sys.exit("the guard did not open the gate")
    null = os.open(os.devnull, os.O_RDONLY)
    os.dup2(null, 0)
    os.close(null)
    os.execvp(command[0], command)


def start(a, run_id):
    """The command at the gate, and its cgroup; nothing of it has run yet.
    Raises Stop when the limits are not as they should be."""
    prctl(36, 1)  # PR_SET_CHILD_SUBREAPER: orphans of the command come to us
    unit = f"llmos-guard-{run_id[:8]}.scope"
    p = subprocess.Popen(
        [a.systemd_run, "--user", "--scope", "--quiet", "--collect", f"--unit={unit}", "-p", f"MemoryMax={a.mem_max}", "-p", "MemorySwapMax=0", "--",
         sys.executable, os.path.abspath(__file__), "--gate", str(os.getpid()), *a.command],
        env=environment(a, run_id), stdin=subprocess.PIPE, start_new_session=True)
    try:
        until, scope = time.monotonic() + a.gate_max, None
        while scope is None:
            if p.poll() is not None:
                raise Stop("watch", f"systemd-run ended with {p.returncode}")
            if time.monotonic() > until:
                raise Stop("watch", f"not in {unit} after {a.gate_max:.0f} s")
            try:
                here = cgroup_of(a, p.pid)
                scope = here if here.endswith("/" + unit) else None
            except FileNotFoundError:
                pass
            time.sleep(0.05)
        check_limit(a, scope)
        if LINUX:
            check_cpus("/proc", p.pid, a.cpus)
        return p, scope
    except BaseException:
        Tree(p.pid, run_id).end(a.grace)
        p.stdin.close()
        raise


def arguments():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--work", required=True)
    p.add_argument("--cpus", required=True, type=lambda s: {int(x) for x in s.split(",")})
    p.add_argument("--mem-max-gib", type=float, required=True)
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
    p.add_argument("--busy", action="append", default=[], metavar="REGEX", help="command line of one more job that goes first; may be repeated")
    p.add_argument("--on-github", action="store_true", help="for trials in a GitHub Actions job: Runner.Worker is this job's own")
    p.add_argument("--docker-socket", default="/var/run/docker.sock", help="where the names of the containers are read")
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
    p.add_argument("--proc-cgroup", default="/proc", help="for tests: where PID/cgroup is")
    p.add_argument("--cgroup-root", default="/sys/fs/cgroup", help="for tests")
    p.add_argument("--systemd-run", default="systemd-run", help="for tests")
    p.add_argument("--nvidia-smi", default="nvidia-smi", help="for tests")
    p.add_argument("--gate-max", type=float, default=10, help="seconds until the cgroup has to be there")
    p.add_argument("command", nargs=argparse.REMAINDER)
    a = p.parse_args()
    a.command = a.command[1:] if a.command[:1] == ["--"] else a.command
    a.busy += [] if a.on_github else [r"Runner\.Worker"]
    a.mem_max = int(a.mem_max_gib * GIB) // 4096 * 4096  # whole pages, as the kernel keeps it
    a.work = os.path.realpath(a.work)
    if not a.command:
        p.error("no command")
    if not os.path.isdir(a.work) or a.work == "/":
        p.error("--work must be a directory of its own")
    if not a.allow_root_disk and os.stat(a.work).st_dev == os.stat("/").st_dev:
        p.error("--work is on the disk of /")
    return a


def main():
    if sys.argv[1:2] == ["--gate"]:
        gate(sys.argv[2], sys.argv[3:])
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

    asked = []
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, lambda n, _f: asked.append(signal.Signals(n).name))
    try:
        pin(a.cpus)
        for port in a.port:
            if port_open(port):
                raise Stop("busy", f"port {port} is taken")
        first = Readings(a, [os.getpid()])
        note(first.take(None, True))
        while not first.foreign.full():  # the CPUs for one window
            time.sleep(min(a.interval, a.foreign_window / 4))
            note(first.take(None, True))
            if asked:
                raise Stop("asked", asked[0])
        cmd, scope = start(a, run_id)
    except Stop as e:
        report.update(outcome="not started", stop=e.args[0], words=e.args[1])
        finish(STOPPED)
    except Exception as e:
        report.update(outcome="not started", stop="watch", words=f"a reading failed: {type(e).__name__}: {e}")
        finish(STOPPED)

    log = open(os.path.join(a.work, "guard.jsonl"), "a")
    tree = Tree(cmd.pid, run_id)
    r, w = os.pipe()
    # A fork of a process with more than one thread may hang: there is one.
    assert threading.active_count() == 1
    watcher = os.fork()
    if watcher == 0:
        try:
            os.setpgid(0, 0)  # with the nvidia-smi it may be waiting for
            os.close(r)
            cmd.stdin.close()
            monitor(a, cmd.pid, run_id, scope, w, log)
        finally:
            os._exit(1)
    os.close(w)

    stop, heard, buf, watched, opened = None, time.monotonic(), b"", False, False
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
                watched = True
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
        elif watched and not opened:  # the monitor is at work: now the command may be
            opened = True
            try:
                cmd.stdin.write(b"go\n")
                cmd.stdin.close()
            except BrokenPipeError:
                pass  # it is gone; the next turn sees that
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
        report.update(stop=stop[0], words=stop[1], **({} if opened else {"outcome": "not started"}))
    else:
        report.update(outcome="done" if status == 0 else "failed", command_status=status)
    if left or ports:
        finish(LEFT)
    finish(STOPPED if stop else (status if 0 <= status < 256 else 1))


if __name__ == "__main__":
    main()
