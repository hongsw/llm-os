"""Exercise supervised host gateway recovery against the repository stub."""
import hashlib
import json
import os
import platform
import runpy
import signal
import subprocess
import sys
import tempfile
import threading
import time
from importlib.metadata import version
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch
from urllib.request import ProxyHandler, Request, build_opener

ROOT = Path(__file__).resolve().parents[2]
STUB = ROOT / "scripts/stub-upstream.py"
MODEL = "saved-smoke-model"
LIMIT = 20
BODY = {"messages": [{"role": "user", "content": "What is a unikernel?"}],
        "temperature": 0, "max_tokens": 8, "stream": False}
CONFIG = """[supervisord]
logfile=supervisor.log
pidfile=supervisor.pid
childlogdir=.
[program:gateway]
directory=%(ENV_APP)s
command=mix run --no-start --no-compile ../bench/autostart/gateway.exs
autostart=true
autorestart=unexpected
startsecs=0
stopasgroup=true
stopwaitsecs=3
"""


def probe(work, supervisor, deadline, previous=None):
    client = build_opener(ProxyHandler({}))
    while time.monotonic() < deadline:
        if supervisor.poll() is not None:
            raise RuntimeError("supervisord exited")
        ready = work / "ready"
        if ready.exists():
            pid, port = map(int, ready.read_text().split())
            if pid != previous:
                # Omit model so the gateway must recover it from setup.json.
                request = Request(f"http://127.0.0.1:{port}/v1/chat/completions",
                                  json.dumps(BODY).encode(), {"Content-Type": "application/json"})
                with client.open(request, timeout=5) as response:
                    reply = json.load(response)
                answer = reply["choices"][0]["message"]["content"]
                if reply["model"] != MODEL or answer != "A unikernel is a single-purpose machine image in":
                    raise RuntimeError(f"unexpected reply: {reply}")
                if time.monotonic() >= deadline:
                    break
                print(f"pid={pid} model={reply['model']} answer={answer!r}", file=sys.stderr)
                return pid
        time.sleep(0.05)
    raise TimeoutError("gateway did not respond within deadline")


def exercise(work, port, trial):
    saved = work / "llmos/setup.json"
    saved.parent.mkdir()
    settings = dict(backend="gateway", upstream=f"http://127.0.0.1:{port}/v1", model=MODEL)
    saved.write_text(json.dumps(settings))
    (work / "supervisord.conf").write_text(CONFIG)
    env = dict(os.environ, APP=str(ROOT / "app"), MIX_ENV="test", UNIAPP_DATA=str(work),
               KERNEL_CMDLINE="llmos.api_key_auto=0", ERL_CRASH_DUMP=str(work / "erl.dump"))
    deadline = time.monotonic() + LIMIT
    with subprocess.Popen(["supervisord", "-n", "-c", "supervisord.conf"], cwd=work,
                          env=env, stdout=sys.stderr) as supervisor:
        try:
            pid = probe(work, supervisor, deadline)
            deadline = time.monotonic() + LIMIT
            os.kill(pid, signal.SIGKILL)
            trial["linux_app"] = {"status": "failed", "reason": "recovery interrupted"}
            probe(work, supervisor, deadline, pid)
            if json.loads(saved.read_text()) != settings:
                raise RuntimeError("saved settings changed")
            trial["linux_app"] = {"status": "ok"}
        except Exception as error:
            if trial["linux_app"]:
                trial["linux_app"]["reason"] = str(error) or type(error).__name__
            for log in work.glob("gateway-*.log"):
                print(log.read_text()[-2000:], file=sys.stderr)
            raise
        finally:
            supervisor.terminate()


def main():
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    trial = dict(id="kill-1", kind="recovery", llm_os=None, linux_app=None)
    log = dict(source="synthetic", device=platform.platform(),
               model_sha256=hashlib.sha256(STUB.read_bytes()).hexdigest(),
               setup=f"stub-upstream.py source SHA256, {MODEL}, {BODY}, {LIMIT}s per phase",
               llm_os_build="not run",
               linux_app_build=(f"host Router subset {revision}, Supervisor {version('supervisor')} "
                                "autostart=true autorestart=unexpected startsecs=0"),
               trials=[trial])
    # The stub reads its CLI arguments at import. Keep its default model distinct.
    with patch.object(sys, "argv", [str(STUB)]):
        handler = runpy.run_path(str(STUB))["H"]
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), handler) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        try:
            exercise(Path(tmp), stub.server_port, trial)
        finally:
            stub.shutdown()
            print(json.dumps(log, indent=2))


if __name__ == "__main__":
    main()
