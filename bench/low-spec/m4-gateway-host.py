#!/usr/bin/env python3
"""m4-gateway-host.py --upstream URL --model NAME [tool-change-test.py options]

Runs scripts/tool-change-test.py (M4 state-changing tools and approval) in
gateway mode, unchanged, except for where llm-os runs: instead of booting the
image with scripts/run.sh under QEMU/KVM, it starts the same Elixir app on
this host with `mix run --no-halt` and the same kernel arguments in
KERNEL_CMDLINE (LlmOs.Cmdline reads that variable first). The questions, the
approval steps and the judging against GET /v1/llmos/status are the harness's
own code. The static NIF is not loaded, which gateway mode does not use.

Needs: Elixir >= 1.18 and `mix deps.get` done in app/. Writes what
tool-change-test.py writes (--out, default build/logs/tool-change.jsonl).
"""
import importlib.util, os, subprocess, sys, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
os.environ.setdefault("HTTP_PORT", "18080")

spec = importlib.util.spec_from_file_location("tct", os.path.join(ROOT, "scripts", "tool-change-test.py"))
tct = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tct)
tst = tct.tst


def boot(mode, args):
    assert mode == "gateway", "only gateway mode runs on the host"
    cmdline = ["llmos.upstream=" + args.upstream, "llmos.upstream_model=" + args.model,
               "llmos.port=" + os.environ["HTTP_PORT"], "llmos.api_key_auto=0", *args.extra]
    env = dict(os.environ, KERNEL_CMDLINE=" ".join(cmdline), MIX_ENV="prod")
    t0 = time.time()
    vm = subprocess.Popen(["mix", "run", "--no-halt"], cwd=os.path.join(ROOT, "app"), env=env,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = []

    def console():
        for raw in vm.stdout:
            log.append("%8.3f %s" % (time.time() - t0, raw.decode(errors="replace").rstrip()))

    threading.Thread(target=console, daemon=True).start()
    while time.time() - t0 < args.boot_timeout:
        try:
            code, st = tst.http("GET", "/v1/llmos/status", timeout=5)
            if code == 200 and st["engine"]["status"] == "ready":
                return vm, log, time.time() - t0
        except Exception:
            pass
        if vm.poll() is not None:
            break
        time.sleep(1)
    stop(vm, log)
    print("\n".join(log[-40:]))
    raise SystemExit("llm-os (host, gateway) never became ready")


def stop(vm, log):
    vm.terminate()
    try:
        vm.wait(10)
    except subprocess.TimeoutExpired:
        vm.kill()
    os.makedirs(os.path.join(ROOT, "build", "logs"), exist_ok=True)
    with open(os.path.join(ROOT, "build", "logs", "m4-gateway-host.log"), "a") as f:
        f.write("\n".join(log) + "\n\n")


tst.boot, tst.stop = boot, stop

if __name__ == "__main__":
    sys.argv = [sys.argv[0], "gateway", *sys.argv[1:]]
    tct.main()
