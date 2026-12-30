#!/usr/bin/env python3
"""smoke-test.py [--kernel asterinas,linux-min] [--require-kvm] [--out DIR]

Does this image boot, and is its core alive? One boot a kernel with a fresh
copy of the model volume, in the reference size (3072 MB, 2 vCPUs, one
inference thread), and the same checks for both kernels (docs/testing.ko.md):

  1 boot        /init runs, the static NIF answers, HTTP listens
  2 first screen   the Flutter screen draws its first question
  3 healthz     GET /healthz is 200
  4 model       the model is loaded and is in GET /v1/models
  5 chat        one short streamed answer: [DONE], text, finish_reason, usage
  6 alive       after that: status ready, state on the disk, nothing fatal on
                the serial port

The answer is judged by its form, never by its words. Nothing is tried twice.
Needs scripts/build.sh, scripts/build-linux-min.sh, scripts/fetch-model.sh and
scripts/mkmodel-volume.sh to have run, and Docker. Exit 0 only if every kernel
passed. Evidence: build/smoke/smoke-<kernel>/ (serial log, screen, result.json).
"""
import os, shutil, sys

import vmtest as v


def smoke(run, kernel):
    disk = os.path.join(run.out, "data.raw")
    iso = run.step("boot image", v.make_iso, kernel, run.out, "")
    shutil.copyfile(os.environ.get("MODEL_IMG", os.path.join(v.BUILD, "model.raw")), disk)
    vm = v.Vm(kernel, run.out, "boot", disk, iso)
    try:
        run.step("init", vm.serial, r"\[init\] init +.*", 30)
        run.step("nif", vm.serial, r"LLMOS nif +loaded.*echo=ok.*", 30)
        run.step("listening", vm.serial, r"LLMOS listening +port=8080.*", 30)
        run.step("first screen", vm.screen, "first-screen")
        run.step("healthz", lambda: v.check(vm.get("/healthz").strip() == "ok", "/healthz does not say ok"))
        run.step("model ready", vm.serial, r"LLMOS model_ready +.*", 90)
        run.step("models", lambda: {"models": v.judge_models(vm.get("/v1/models"))})
        run.step("chat", lambda: v.judge_stream(*vm.stream([{"role": "user", "content": "Say hello."}], 24 if v.KVM else 6)))

        def alive():
            st = vm.get("/v1/llmos/status")
            v.check(st["engine"]["status"] == "ready", f"engine {st['engine']['status']} {st['engine'].get('error')}")
            v.check(st["engine"]["totals"]["requests"] == 1, f"requests {st['engine']['totals']}")
            v.judge_audit(vm.get("/v1/llmos/audit"), 1)
            v.judge_serial(vm.text())
            return {"last_generation": st["engine"]["last_generation"], "memory": st["memory"]}
        run.step("still alive", alive)
    finally:
        vm.off()
        for f in (disk, iso):
            if f and os.path.exists(f):
                os.remove(f)


if __name__ == "__main__":
    sys.exit(v.main("smoke", {"smoke": smoke}))
