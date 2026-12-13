#!/bin/sh
set -eu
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
compiler=$(docker create ghcr.io/gleam-lang/gleam:v1.12.0-erlang)
trap 'docker rm -f "$compiler" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
docker cp "$compiler":/usr/bin/gleam "$work/gleam"
docker rm "$compiler" >/dev/null
docker run --rm -u "$(id -u):$(id -g)" -v "$work/gleam:/usr/local/bin/gleam:ro" -v "$work/src:/src" -v "$work:/out" -w /src erlang:27 \
  sh -c 'gleam build --target erlang && erlc -o /out src/supervisor.erl && cp build/dev/erlang/llmos_microkit/ebin/service.beam /out/service.beam'
"${PACKBEAM:-/tmp/atomvm-unix/tools/packbeam/PackBEAM}" "$out" "$work/supervisor.beam" "$work/service.beam"
