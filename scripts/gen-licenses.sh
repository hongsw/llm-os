#!/usr/bin/env bash
# gen-licenses.sh [out.md]        (default licenses/dependencies.md)
#
# Regenerates the dependency tables of THIRD_PARTY_LICENSES.md from the lock
# files, so that a lock file change is one command away from an updated list:
#
#   app/mix.lock                       Hex packages in the release (hex.pm API)
#   examples/apps/hello/mix.lock       the example app (its libraries are llm-os's)
#   native/llmos_nif/Cargo.lock        Rust crates linked into beam.smp: with cargo,
#                                      exactly the crates of the image's build
#                                      (`cargo tree`, target x86_64-unknown-linux-musl,
#                                      features "llm llama", normal dependencies only);
#                                      without cargo, every crate in the lock (crates.io API)
#   Asterinas Cargo.lock at ASTERINAS_REF   crates compiled into the kernel (fetched from
#                                      GitHub at the pinned commit; crates.io API). A
#                                      superset: the lock covers the whole workspace
#   ui/flutter/pubspec.lock            Dart packages of the home screen (pub.dev tags)
#   examples/apps/hello/screen/pubspec.lock
#
# Licenses are the SPDX expressions the registries publish for each package.
# Responses are cached in build/license-cache (delete it to refresh). Network
# access is needed; no credentials are used. The User-Agent names this
# project only, as crates.io asks of automated clients.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-$ROOT/licenses/dependencies.md}
UP=$ROOT/upstream/elixir_unikernel
ASTERINAS_REF=${ASTERINAS_REF:-$(sed -n 's/^ASTERINAS_REF *?= *//p' "$UP/Makefile" 2>/dev/null | head -1)}
mkdir -p "$(dirname "$OUT")" "$ROOT/build/license-cache"

NIF_TREE=""
if command -v cargo >/dev/null; then
  NIF_TREE=$(cargo tree --manifest-path "$ROOT/native/llmos_nif/Cargo.toml" --locked \
    --target x86_64-unknown-linux-musl --no-default-features --features "llm llama" \
    -e normal --prefix none --format '{p}|{l}|{r}' 2>/dev/null | sort -u || true)
fi

ROOT="$ROOT" OUT="$OUT" ASTERINAS_REF="$ASTERINAS_REF" NIF_TREE="$NIF_TREE" python3 -I - <<'PY'
import hashlib, json, os, re, sys, time, urllib.request

ROOT = os.environ["ROOT"]; OUT = os.environ["OUT"]; REF = os.environ["ASTERINAS_REF"]
CACHE = os.path.join(ROOT, "build", "license-cache")
UA = "llm-os-gen-licenses (https://github.com/hongsw/llm-os)"
_last = [0.0]

def get(url, parse=json.loads):
    path = os.path.join(CACHE, hashlib.sha256(url.encode()).hexdigest())
    if os.path.exists(path):
        with open(path, "rb") as f:
            body = f.read()
    else:
        wait = 1.0 - (time.time() - _last[0])  # one request a second (crates.io policy)
        if wait > 0: time.sleep(wait)
        req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=30) as r: body = r.read()
        except Exception as e:
            print(f"  {url}: {e}", file=sys.stderr); return None
        finally:
            _last[0] = time.time()
        with open(path, "wb") as f: f.write(body)
    try:
        return parse(body.decode())
    except Exception:
        return None

def md(rows, head):
    out = ["| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    out += ["| " + " | ".join(str(c) for c in r) + " |" for r in rows]
    return "\n".join(out)

def hex_rows(lock):
    rows = []
    text = open(lock).read()
    for name, pkg, ver in re.findall(r'^  "([^"]+)": \{:hex, :([a-z0-9_]+), "([^"]+)"', text, re.M):
        meta = (get(f"https://hex.pm/api/packages/{pkg}") or {}).get("meta", {})
        lic = " OR ".join(meta.get("licenses") or ["?"])
        links = meta.get("links") or {}
        src = next((v for k, v in links.items() if k.lower() in ("github", "source", "gitlab")), f"https://hex.pm/packages/{pkg}")
        rows.append((name, ver, lic, src))
    return rows

def cargo_lock(text):
    pkgs = []
    for block in text.split("[[package]]")[1:]:
        n = re.search(r'^name = "([^"]+)"', block, re.M); v = re.search(r'^version = "([^"]+)"', block, re.M)
        s = re.search(r'^source = "([^"]+)"', block, re.M)
        pkgs.append((n.group(1), v.group(1), s.group(1) if s else None))
    return pkgs

def crate(name, ver):
    v = (get(f"https://crates.io/api/v1/crates/{name}/{ver}") or {}).get("version") or {}
    c = (get(f"https://crates.io/api/v1/crates/{name}") or {}).get("crate") or {}
    return v.get("license") or "?", c.get("repository") or f"https://crates.io/crates/{name}"

def nif_rows():
    tree = os.environ.get("NIF_TREE", "").strip()
    if tree:
        rows = []
        for line in tree.splitlines():
            p, lic, repo = (line.split("|") + ["", ""])[:3]
            name, ver = p.split(" ")[0], p.split(" ")[1].lstrip("v")
            rows.append((name, ver, lic or ("Apache-2.0" if name == "llmos_nif" else "?"), repo or f"https://crates.io/crates/{name}"))
        return rows, "`cargo tree` for the image's build (target x86_64-unknown-linux-musl, features `llm llama`, normal dependencies)"
    rows = []
    for n, v, s in cargo_lock(open(os.path.join(ROOT, "native/llmos_nif/Cargo.lock")).read()):
        if s is None:
            rows.append((n, v, "Apache-2.0", "this repository")); continue
        lic, repo = crate(n, v); rows.append((n, v, lic, repo))
    return rows, "every crate in Cargo.lock (cargo was not available: a superset of what is linked)"

def asterinas_rows():
    if not REF: return [], "no ASTERINAS_REF"
    sha = (get(f"https://api.github.com/repos/asterinas/asterinas/commits/{REF}") or {}).get("sha") or REF
    text = get(f"https://raw.githubusercontent.com/asterinas/asterinas/{sha}/Cargo.lock", parse=lambda s: s)
    if not text: return [], f"Cargo.lock at {sha} could not be fetched"
    rows = []
    for n, v, s in cargo_lock(text):
        if s is None:
            rows.append((n, v, "MPL-2.0 (Asterinas)", f"https://github.com/asterinas/asterinas/tree/{sha}"))
        elif s.startswith("registry+"):
            lic, repo = crate(n, v); rows.append((n, v, lic, repo))
        else:
            url = s.split("#")[0].replace("git+", "")
            m = re.match(r"https://github.com/([^/?]+/[^/?#]+)", url)
            def repo_license(full):
                return ((get(f"https://api.github.com/repos/{full}/license") or {}).get("license") or {}).get("spdx_id")
            lic, note = (repo_license(m.group(1)) if m else None), "git, repository license"
            if m and not lic:  # a fork without its own license file in the API: the upstream's
                parent = ((get(f"https://api.github.com/repos/{m.group(1)}") or {}).get("parent") or {}).get("full_name")
                lic, note = (repo_license(parent) if parent else None), f"git fork of {parent}"
            rows.append((n, v, f"{lic} ({note})" if lic and lic != "NOASSERTION" else "? (git dependency)", url))
    return rows, f"Cargo.lock of asterinas/asterinas at `{sha}` (the whole workspace: a superset of what the kernel links)"

def pub_rows(lock):
    rows = []
    if not os.path.exists(lock): return rows
    cur = None; pk = {}
    for line in open(lock):
        m = re.match(r"^  ([a-z0-9_]+):\s*$", line)
        if m: cur = m.group(1); pk[cur] = {}; continue
        m = re.match(r'^    (dependency|source|version): "?([^"\n]+)"?', line)
        if m and cur: pk[cur][m.group(1)] = m.group(2)
    for name, d in sorted(pk.items()):
        if d.get("source") == "sdk":
            lic, src = "BSD-3-Clause (Flutter SDK)", "https://github.com/flutter/flutter"
        else:
            tags = (get(f"https://pub.dev/api/packages/{name}/score") or {}).get("tags", [])
            spdx = {"bsd-3-clause": "BSD-3-Clause", "mit": "MIT", "apache-2.0": "Apache-2.0", "bsd-2-clause": "BSD-2-Clause"}
            ls = [spdx.get(t[8:], t[8:]) for t in tags if t.startswith("license:") and t[8:] not in ("fsf-libre", "osi-approved")]
            lic, src = (" / ".join(ls) or "?"), f"https://pub.dev/packages/{name}"
        rows.append((name, d.get("version", "?"), lic, d.get("dependency", ""), src))
    return rows

head4 = ["package", "version", "license (SPDX)", "source"]
parts = ["<!-- Generated by scripts/gen-licenses.sh. Do not edit by hand: change a lock file and run it again. -->",
         "# llm-os dependency licenses (generated)", "",
         "What the registries publish for each package pinned in this repository's lock files. "
         "See [THIRD_PARTY_LICENSES.md](../THIRD_PARTY_LICENSES.md) for the components outside the lock files and for what distribution requires.", ""]

rows = hex_rows(os.path.join(ROOT, "app/mix.lock"))
parts += ["## Hex packages in the release (`app/mix.lock`)", "", "Compiled into `/rel` in the image.", "", md(rows, head4), ""]

rows = hex_rows(os.path.join(ROOT, "examples/apps/hello/mix.lock"))
parts += ["## Example app hello (`examples/apps/hello/mix.lock`)", "",
          "Needed to compile the example; the package does not carry them (llm-os's copies are used).", "", md(rows, head4), ""]

rows, how = nif_rows()
parts += ["## Rust crates linked into `beam.smp` (`native/llmos_nif/Cargo.lock`)", "", f"Listed from {how}.", "", md(rows, head4), ""]

rows, how = asterinas_rows()
parts += ["## Rust crates of the Asterinas kernel", "", f"Listed from {how}.", "", md(rows, head4) if rows else "_not available_", ""]

head5 = ["package", "version", "license", "dependency", "source"]
for title, lock in [("home screen (`ui/flutter/pubspec.lock`)", "ui/flutter/pubspec.lock"),
                    ("example app screen (`examples/apps/hello/screen/pubspec.lock`)", "examples/apps/hello/screen/pubspec.lock")]:
    rows = pub_rows(os.path.join(ROOT, lock))
    parts += [f"## Dart packages of the {title}", "",
              "`transitive` includes packages only the tests use (`flutter_test`); they are not in the image. "
              "What the compiled screen contains is listed, with full license texts, in its `flutter_assets/NOTICES.Z`.", "",
              md(rows, head5) if rows else "_no lock file_", ""]

with open(OUT, "w") as f: f.write("\n".join(parts))
print(f"wrote {OUT}")
PY
