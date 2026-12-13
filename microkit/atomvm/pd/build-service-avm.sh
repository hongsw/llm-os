#!/bin/sh
set -eu
if [ "$#" -ne 1 ]; then
    echo "usage: $0 OUTPUT.avm" >&2
    exit 2
fi
out=$1
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=${TMPDIR:-/tmp}/microkit-gleam-service-$$
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"
cp -R "$root/gleam" "$work/src"
rm -rf "$work/src/build"
# AtomVM v0.6.6 explicitly rejects OTP-28 BEAM atom tables.  Extract the
# official 1.12.0 compiler, then run that exact compiler against OTP 27.
# This keeps the requested Gleam version fixed without claiming an OTP-28
# archive can run on the pinned VM.
GLEAM_IMAGE=${GLEAM_IMAGE:-ghcr.io/gleam-lang/gleam@sha256:335156c1409b4789efeb9bab20c8288ad1dcc0eab0a8c4ce1fdd2133f5a4d1ca}
ERLANG_IMAGE=${ERLANG_IMAGE:-erlang@sha256:b74ecf6600ca95bc39aa40f72bf1ab81e6f449baf9f1960c87d2df203096a23a}
PACKBEAM=${PACKBEAM:?Set PACKBEAM to the PackBEAM binary built from AtomVM v0.6.6}
compiler=$(docker create --platform linux/amd64 "$GLEAM_IMAGE")
trap 'docker rm -f "$compiler" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
docker cp "$compiler":/usr/bin/gleam "$work/gleam"
docker rm "$compiler" >/dev/null
docker run --rm --platform linux/amd64 -u "$(id -u):$(id -g)" -v "$work/gleam:/usr/local/bin/gleam:ro" -v "$work/src:/src" -v "$work:/out" -w /src "$ERLANG_IMAGE" \
  sh -c 'gleam build --target erlang && erlc -o /out src/supervisor.erl && cp build/dev/erlang/llmos_microkit/ebin/service.beam /out/service.beam'
"$PACKBEAM" "$out" "$work/supervisor.beam" "$work/service.beam"
