#!/usr/bin/env bash
# build-app.sh <app-src-dir> [out-root]     (default out-root: build/apps)
#
# Packs an llm-os app (docs/apps/README.md) as <out-root>/<id>/, the layout
# LlmOs.Apps loads from /opt/apps or <data>/apps:
#
#   <id>/llmos-app.json                  copied from <app-src-dir>
#   <id>/lib/<name>-<vsn>/{ebin,priv}    kind "otp": the app and the libraries
#                                        it needs that llm-os does not have
#   <id>/bin/...                         kind "exec": copied from <app-src-dir>/bin
#   <id>/screen/{flutter_assets,app.so}  when <app-src-dir>/screen/pubspec.yaml exists
#
# The OTP part is compiled in the image's own Elixir/OTP (Docker image
# llmos-elixir, made by scripts/build.sh images), so its .beam files load in
# the image. The screen is compiled with the image's Flutter (builder/
# app-screen.Dockerfile) against build/flutter-engine when it exists (AOT
# app.so), else for the debug engine.
#
# Nothing here needs llm-os's sources, and llm-os needs nothing of the app's:
# an app kept in another (even private) repository is built from its own
# checkout and only the package lands on the data volume (scripts/
# mkmodel-volume.sh with APPS=<out-root>), never in this repository.
#
# LOCAL=1 compiles the OTP part with the host's mix instead (for a quick
# check against `mix test`/`mix run`; the .beam files then match the host's
# Elixir, not necessarily the image's) and skips the screen.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=$(cd "${1:?usage: build-app.sh <app-src-dir> [out-root]}" && pwd)
OUTROOT=${2:-$ROOT/build/apps}
mkdir -p "$OUTROOT"; OUTROOT=$(cd "$OUTROOT" && pwd)
MANIFEST="$SRC/llmos-app.json"
[ -f "$MANIFEST" ] || { echo "no llmos-app.json in $SRC" >&2; exit 1; }
field() { python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); v=m
for k in sys.argv[2].split("."): v=(v or {}).get(k)
print(v if v is not None else "")' "$MANIFEST" "$1"; }
ID=$(field id); KIND=$(field kind)
[[ "$ID" =~ ^[a-z][a-z0-9_]{0,31}$ ]] || { echo "bad id '$ID'" >&2; exit 1; }
OUT="$OUTROOT/$ID"; rm -rf "$OUT"; mkdir -p "$OUT"
cp "$MANIFEST" "$OUT/"

# Libraries llm-os already runs (its mix.lock): llm-os's copy is used, so
# they are left out of the package (LlmOs.Apps would skip them anyway).
PROVIDED=$(sed -n 's/^  "\([a-z_0-9]*\)": {.*/\1/p' "$ROOT/app/mix.lock" | tr '\n' ' ')

pack_libs() { # <_build/prod/lib dir> <out>
  local lib=$1 out=$2 n
  for d in "$lib"/*/; do
    n=$(basename "$d")
    case " $PROVIDED " in *" $n "*) continue ;; esac
    [ -d "$d/ebin" ] || continue
    vsn=$(sed -n 's/.*{vsn, *"\([^"]*\)".*/\1/p' "$d/ebin/$n.app" | head -1)
    mkdir -p "$out/lib/$n-${vsn:-0}"
    cp -R "$d/ebin" "$out/lib/$n-${vsn:-0}/"
    # priv may be a symlink into the source tree under mix
    [ ! -e "$d/priv" ] || cp -RL "$d/priv" "$out/lib/$n-${vsn:-0}/"
  done
}

if [ "$KIND" = otp ]; then
  if [ "${LOCAL:-}" = 1 ]; then
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    (cd "$SRC" && MIX_ENV=prod MIX_BUILD_PATH="$tmp/_build" MIX_DEPS_PATH="$tmp/deps" \
       sh -c 'mix deps.get --only prod >/dev/null && mix compile >/dev/null')
    pack_libs "$tmp/_build/lib" "$OUT"
  else
    docker image inspect llmos-elixir >/dev/null 2>&1 || { echo "no llmos-elixir image: scripts/build.sh images" >&2; exit 1; }
    docker run --rm -v "$SRC":/appsrc:ro -v "$OUT":/out -e PROVIDED="$PROVIDED" -e UIDGID="$(id -u):$(id -g)" \
      llmos-elixir sh -ec '
        cp -R /appsrc /work && cd /work && rm -rf _build deps screen/build screen/.dart_tool
        export MIX_ENV=prod LANG=C.UTF-8
        mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null
        mix deps.get --only prod >/dev/null && mix compile >/dev/null
        for d in _build/prod/lib/*/; do
          n=$(basename "$d")
          case " $PROVIDED " in *" $n "*) continue ;; esac
          [ -d "$d/ebin" ] || continue
          vsn=$(sed -n "s/.*{vsn, *\"\([^\"]*\)\".*/\1/p" "$d/ebin/$n.app" | head -1)
          mkdir -p "/out/lib/$n-${vsn:-0}"
          cp -R "$d/ebin" "/out/lib/$n-${vsn:-0}/"
          [ ! -e "$d/priv" ] || cp -RL "$d/priv" "/out/lib/$n-${vsn:-0}/"
        done
        elixir --version | tail -1 > /out/lib/.built-with
        chown -R "$UIDGID" /out'
  fi
  echo "app $ID: libraries $(ls "$OUT/lib" | tr '\n' ' ')"
fi

if [ "$KIND" = exec ] || [ -d "$SRC/bin" ]; then
  [ ! -d "$SRC/bin" ] || cp -R "$SRC/bin" "$OUT/"
fi

if [ -f "$SRC/screen/pubspec.yaml" ] && [ "${LOCAL:-}" != 1 ]; then
  ENGINE_DIR="$ROOT/build/flutter-engine"; MODE=release
  if [ ! -f "$ENGINE_DIR/libflutter_engine.so" ]; then
    MODE=debug; ENGINE_DIR=$(mktemp -d)
  fi
  docker buildx build --target out --output "type=local,dest=$OUT/screen" \
    --build-arg FLUTTER_MODE="$MODE" --build-context app="$SRC/screen" \
    --build-context engine="$ENGINE_DIR" -f "$ROOT/builder/app-screen.Dockerfile" "$ROOT"
  echo "app $ID: screen ($MODE) $(du -sh "$OUT/screen" | cut -f1)"
fi
du -sh "$OUT"
