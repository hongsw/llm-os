#!/usr/bin/env python3
"""clock-test.py [case...]

What a guest's wall clock says right after boot, and what that does to signed
admin tokens (docs/admin-token.ko.md 5절). For every case it boots the image
with scripts/run.sh, a throwaway Ed25519 key on the command line
(llmos.admin_key=) and the QEMU real-time clock set as the case says, then:

  * reads the guest's clock from the `date` header of its answers and prints
    it next to the host's (offset in seconds),
  * sends `POST /v1/llmos/setup` from the host (the network, so the `setup`
    scope is needed) with tokens signed for the host's real time: fresh
    (iat = now, ttl 300), expired 10 minutes, 2 hours and 5 hours ago
    (each lived 300 s), issued 2 hours ahead. The body is not a valid setup choice, so an accepted token gets 400
    and changes nothing; a refused one gets 403 with its `error.code`.

Cases (QEMU `-rtc`): utc (QEMU's default), seoul (the RTC 9 hours ahead:
a local-time hardware clock on a Korean host, which is what VirtualBox gives
unless the VM's hardware clock is set to UTC), newyork (5 hours behind, the
same west of UTC), unset (`base=2020-01-01`, a board whose clock was never
set), ahead (one day ahead). Default: all of them. KERNEL=asterinas|linux-min as in run.sh.

CLOCK_WAIT=<seconds> reads the guest's clock once more that long after the
tokens (drift without NTP).

Needs the KVM host and OpenSSL 3 (signing); otherwise standard library only. Exit status 0 when every
case ran (whatever the answers were); the table is the result.
"""
import base64, email.utils, json, os, re, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = os.environ.get("HTTP_PORT", "18080")
BOOT_TIMEOUT = float(os.environ.get("BOOT_TIMEOUT", "120"))
WAIT = int(os.environ.get("CLOCK_WAIT", "0"))
KID = "clock-test"


def b64(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def openssl(*args):
    return subprocess.run(["openssl", *args], capture_output=True, check=True).stdout


def keypair(dir):
    """A throwaway Ed25519 key with OpenSSL 3: (private key file, raw public key)."""
    key = os.path.join(dir, "admin.pem")
    openssl("genpkey", "-algorithm", "ed25519", "-out", key)
    der = openssl("pkey", "-in", key, "-pubout", "-outform", "DER")
    return key, der[-32:]


def sign(key, iat, exp, jti):
    payload = {"llmos_admin_token": 1, "kid": KID, "scope": ["setup"], "iat": iat, "exp": exp, "jti": "clocktest_" + jti}
    p = b64(json.dumps(payload, separators=(",", ":")).encode())
    msg = key + ".msg"  # Ed25519 signs in one shot: OpenSSL wants a file, not a pipe
    with open(msg, "wb") as f:
        f.write(("llmos1." + p).encode())
    sig = openssl("pkeyutl", "-sign", "-inkey", key, "-rawin", "-in", msg)
    return "llmos1." + p + "." + b64(sig)


def cases():
    """name -> (QEMU -rtc value, what it stands for). Computed at boot time.
    QEMU may run inside Docker (scripts/qemu.sh) where TZ does not reach it,
    so local-time clocks are given as explicit start times."""
    def at(offset):
        return "base=" + time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(time.time() + offset))
    return {
        "utc": (lambda: "base=utc", "QEMU default"),
        "seoul": (lambda: at(9 * 3600), "local-time RTC, UTC+9 (VirtualBox default on a Korean host)"),
        "newyork": (lambda: at(-5 * 3600), "local-time RTC, UTC-5"),
        "unset": (lambda: "base=2020-01-01T00:00:00", "clock never set"),
        "ahead": (lambda: at(86400), "one day ahead"),
    }


def post(token):
    req = urllib.request.Request("http://127.0.0.1:%s/v1/llmos/setup" % PORT, b'{"backend":"clock-test"}',
                                 {"content-type": "application/json", "x-llmos-admin-token": token})
    try:
        with urllib.request.urlopen(req, timeout=10) as res:
            return res.status, None, res.headers.get("date")
    except urllib.error.HTTPError as e:
        body = json.loads(e.read() or b"{}")
        return e.code, body.get("error", {}).get("code"), e.headers.get("date")


def run(name, rtc, what, priv, pub):
    env = dict(os.environ, NO_KEY="1", MODEL_IMG="", QEMU_RTC=rtc, LLMOS_QEMU_NAME="llmos-clock-test-" + PORT)
    vm = subprocess.Popen([ROOT + "/scripts/run.sh", "llmos.admin_key=%s:%s" % (KID, b64(pub))],
                          env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    up = threading.Event(); log = []

    def console():
        for raw in vm.stdout:
            line = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", raw.decode(errors="replace")).strip()
            log.append(line)
            if "LLMOS listening" in line:
                up.set()
        up.set()

    threading.Thread(target=console, daemon=True).start()
    try:
        up.wait(BOOT_TIMEOUT)
        if not any("LLMOS listening" in l for l in log):
            print("\n".join(log[-30:]))
            return {"case": name, "error": "no 'LLMOS listening'"}
        now = int(time.time())
        tokens = {
            "fresh": sign(priv, now, now + 300, "fresh"),
            "expired_10m": sign(priv, now - 900, now - 600, "exp10m"),
            "expired_2h": sign(priv, now - 7500, now - 7200, "exp2h"),
            "expired_5h": sign(priv, now - 18100, now - 17800, "exp5h"),
            "future_2h": sign(priv, now + 7200, now + 7500, "fut2h"),
        }
        row = {"case": name, "what": what,
               "console": [l for l in log if "LLMOS listening" in l or "clock" in l]}
        for k, t in tokens.items():
            status, code, date = post(t)
            row[k] = "%d %s" % (status, code or ("accepted" if status == 400 else ""))
            if date:
                guest = int(email.utils.parsedate_to_datetime(date).timestamp())
                row["guest_clock"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(guest))
                row["offset_s"] = guest - int(time.time())
        if WAIT:
            time.sleep(WAIT)
            with urllib.request.urlopen("http://127.0.0.1:%s/healthz" % PORT, timeout=10) as res:
                guest = int(email.utils.parsedate_to_datetime(res.headers["date"]).timestamp())
            row["offset_after_%ds" % WAIT] = guest - int(time.time())
        return row
    finally:
        vm.terminate()
        try:
            vm.wait(10)
        except subprocess.TimeoutExpired:
            vm.kill()
        subprocess.run(["docker", "rm", "-f", "llmos-clock-test-" + PORT], capture_output=True)


def main():
    priv, pub = keypair(tempfile.mkdtemp(prefix="llmos-clock-"))
    all_cases = cases()
    names = sys.argv[1:] or list(all_cases)
    rows = []
    for n in names:
        rtc, what = all_cases[n]
        row = run(n, rtc(), what, priv, pub)
        print(json.dumps(row), flush=True)
        rows.append(row)
    print("kernel=%s host=%s" % (os.environ.get("KERNEL", "asterinas"), time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())))
    return 0 if all("error" not in r for r in rows) else 1


if __name__ == "__main__":
    sys.exit(main())
