#!/usr/bin/env python3
"""e2e-test.py [first-boot] [approval] [--kernel asterinas,linux-min] [--require-kvm]

What a person does with the machine, from power on, on both kernels with the
same checks (docs/testing.ko.md):

  first-boot   Real 0.5B model, the Flutter screen and the PS/2 keyboard:
               language, who answers, time zone, one chat turn. The power is
               cut, and the next boot has the choices, does not ask again and
               answers.
  approval     Fake engine (gateway mode), so no answer of a model decides:
               an external API with a key is set up over HTTP, a tool call
               asks for a change, which happens after an approval with the
               right token only; the audit log says so. The power is cut with
               another change waiting: the setup and the log are kept, the
               setting is back at its default and the waiting change is gone
               (docs/persistence.ko.md 4.2). The key is nowhere to be read.

What the keys and requests did is read from the machine's API, not from the
screen; the screens are kept to be looked at. Evidence: build/e2e/.
"""
import os, secrets, shutil, sys

import vmtest as v
from vmtest import check


def first_boot(run, kernel):
    disk = os.path.join(run.out, "data.raw")
    iso = run.step("boot image", v.make_iso, kernel, run.out, "")
    shutil.copyfile(os.environ.get("MODEL_IMG", os.path.join(v.BUILD, "model.raw")), disk)
    vm = None

    def ready(tag):
        nonlocal vm
        vm = v.Vm(kernel, run.out, tag, disk, iso)
        vm.serial(r"LLMOS model_ready +.*", 120)
        vm.serial(r"LLMOS ui \| .*status builtin ready.*", 60)
        return vm.screen("1-start")

    # Keys typed before the next screen is there would go to the one before.
    def press(keys, screen, fn=None):
        before = vm.shot()
        vm.keys(keys)
        if fn:
            vm.until(f"{screen} in /v1/llmos/setup", lambda: fn(vm.get("/v1/llmos/setup")), 20)
        vm.new_screen(before, screen)

    def chat():
        before = vm.shot()
        vm.keys("Say hello.\n")

        def answered():
            e = vm.get("/v1/llmos/status")["engine"]
            return e["totals"]["requests"] == 1 and not e["busy"] and e
        e = vm.until("answer to what was typed", answered, 120)
        vm.new_screen(before, "5-chat")
        last = e["last_generation"]
        check(last["finish_reason"] in ("stop", "length") and last["completion_tokens"] > 0, f"last generation {last}")
        return {"completion_tokens": last["completion_tokens"]}

    try:
        run.step("boot 1: first screen", ready, "boot1")
        s = vm.get("/v1/llmos/setup")
        run.step("nothing is chosen yet", lambda: check(s["needed"] and s["lang"] is None, f"{s['needed']} {s['lang']}"))
        run.step("key 2: English", press, "2", "2-language", lambda s: s["lang"] == "en")
        run.step("key 1: the model on this machine", press, "1", "3-backend",
                 lambda s: (s["current"] or {}).get("backend") == "builtin")
        run.step("typed seoul: time zone", press, "seoul\n", "4-time-zone", lambda s: s["current"].get("tz") == "Asia/Seoul")
        run.step("typed a message: an answer", chat)
        vm.off()
        run.step("boot 2 after a power cut", ready, "boot2")

        def kept():
            s = vm.get("/v1/llmos/setup")
            c = s["current"] or {}
            got = (s["needed"], s["lang"], c.get("backend"), c.get("tz"))
            check(got == (False, "en", "builtin", "Asia/Seoul"), f"after the power cut: {got}")
            v.judge_audit(vm.get("/v1/llmos/audit"), 2)
        run.step("the choices are kept", kept)
        run.step("key 1: straight to the chat", press, "1", "2-chat")
        run.step("typed a message: an answer", chat)
    finally:
        vm and vm.off()
        for f in (disk, iso):
            if f and os.path.exists(f):
                os.remove(f)


def approval(run, kernel):
    token, key = "e2e-" + secrets.token_hex(8), "sk-e2e-" + secrets.token_hex(12)
    iso = run.step("boot image", v.make_iso, kernel, run.out, "llmos.admin_token=" + token)
    disk = v.empty_disk(os.path.join(run.out, "data.raw"))
    fake, vm, said = v.FakeEngine(), None, []

    def boot(tag):
        nonlocal vm
        vm = v.Vm(kernel, run.out, tag, disk, iso, "llmos.admin_token=" + token, model=False)
        return vm.serial(r"LLMOS listening +port=8080.*", 60)

    def http(*a, **k):
        r = vm.http(*a, **k)
        said.append(str(r))
        return r

    def values():
        s = http("GET", "/v1/llmos/status")[1]["settings"]
        return s["temperature"], s["changes_applied"]

    def ask(args):
        code, r = http("POST", "/v1/chat/completions", {
            "messages": [{"role": "user", "content": f"Set the default temperature. CALL {args}"}],
            "tools": [{"type": "function", "function": {"name": "llmos_set_generation"}}]})
        ap = (r.get("llmos") or {}).get("approval") if code == 200 else None
        check(ap, f"no approval asked for: HTTP {code} {r}")
        return ap["id"]

    def decide(id, decision, tok=None):
        return http("POST", f"/v1/llmos/approvals/{id}", {"decision": decision}, token=tok)

    def reaches_api():
        n = len(fake.requests)
        code, r = http("POST", "/v1/chat/completions", {"messages": [{"role": "user", "content": "hi"}]})
        check(code == 200 and r["choices"][0]["message"]["content"] == fake.MARK, f"HTTP {code} {r}")
        check([q["auth"] for q in fake.requests[n:]] == ["Bearer " + key], "the API did not get the key, once")

    def set_up():
        want = {"backend": "gateway", "upstream": fake.url, "model": "fake", "api_key": key, "lang": "en", "tz": "Asia/Seoul"}
        code, _ = http("POST", "/v1/llmos/setup", want)
        check(code == 403, f"without a token: HTTP {code}")
        check(http("GET", "/v1/llmos/setup")[1]["needed"], "the refused setup was made")
        code, r = http("POST", "/v1/llmos/setup", want, token=token)
        check(code == 200 and r["saved"] is True, f"with the token: HTTP {code} {r}")

    def refused():
        id, s0 = ask('{"temperature": 0.3}'), values()
        check(s0[1] == 0, f"a change before the approval: {s0}")
        for tok in (None, "wrong-" + token):
            code, _ = decide(id, "approve", tok)
            check(code == 403 and values() == s0, f"token {'missing' if tok is None else 'wrong'}: HTTP {code}, {values()}")
        code, _ = decide(id, "deny")
        check(code == 200 and values() == s0, f"denied: HTTP {code}, {values()}")
        code, _ = decide(id, "approve", token)
        check(code == 404 and values() == s0, f"approved after the denial: HTTP {code}, {values()}")

    def approved():
        id = ask('{"temperature": 0.3}')
        code, r = decide(id, "approve", token)
        check(code == 200 and values() == (0.3, 1), f"HTTP {code}, {values()}")
        check(fake.requests[-1]["body"]["messages"][-1]["role"] == "tool", "the model was not told the result")
        sets = [e for e in v.judge_audit(http("GET", "/v1/llmos/audit")[1], 1) if e["change"] == "set"]
        check(len(sets) == 1 and sets[0].get("approval") == id, f"audit: {sets}")

    waiting = None

    def kept():
        s = http("GET", "/v1/llmos/setup")[1]
        c = s["current"] or {}
        got = (s["needed"], s["lang"], c.get("backend"), c.get("upstream"), c.get("tz"), s["has_api_key"])
        check(got == (False, "en", "gateway", fake.url, "Asia/Seoul", True), f"after the power cut: {got}")
        log = v.judge_audit(http("GET", "/v1/llmos/audit")[1], 2)
        check(sum(e["change"] == "set" for e in log) == 1, "the change is not in the log once")
        check(values()[1] == 0 and values()[0] != 0.3, f"the setting is not at its default: {values()}")
        code, _ = decide(waiting, "approve", token)
        check(code == 404 and values()[1] == 0, f"the change that was waiting: HTTP {code}, {values()}")

    def no_key():
        for what, text in [("the serial port", open(os.path.join(run.out, "boot1.serial.log"), "rb").read().decode("utf-8", "replace")),
                           ("the serial port", vm.text()), ("an HTTP answer", "".join(said))]:
            check(key not in text, "the API key is on " + what)

    try:
        run.step("boot 1", boot, "boot1")
        run.step("external API: refused without a token, saved with it", set_up)
        run.step("a chat reaches the API with the key", reaches_api)
        run.step("no change without the right token, or after a denial", refused)
        run.step("the change after an approval, and in the audit log", approved)
        waiting = run.step("another change waits", ask, '{"temperature": 0.9}')
        vm.off()
        run.step("boot 2 after a power cut", boot, "boot2")
        run.step("setup and log are kept, the waiting change is not", kept)
        run.step("a chat reaches the API with the saved key", reaches_api)
        run.step("the key is nowhere to be read", no_key)
    finally:
        vm and vm.off()
        fake.close()
        for f in (disk, iso):
            if f and os.path.exists(f):
                os.remove(f)


if __name__ == "__main__":
    sys.exit(v.main("e2e", {"first-boot": first_boot, "approval": approval}))
