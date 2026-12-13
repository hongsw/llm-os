#!/usr/bin/env bash
# build-asterinas.sh <git-ref> <initramfs.cpio.gz> <build-dir>
# Runs upstream's scripts/build-asterinas.sh with our extra kernel patches
# (builder/asterinas-patches/*.patch) applied after upstream's own. The
# upstream script takes its patches from the directory next to it, so both
# sets are staged side by side in <build-dir>/asterinas-stage and the staged
# copy of the script is the one that runs. Nothing in the submodule changes.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); UP=$ROOT/upstream/elixir_unikernel
BUILD=$3; STAGE=$BUILD/asterinas-stage
rm -rf "$STAGE"; mkdir -p "$STAGE/scripts" "$STAGE/builder/asterinas-patches"
cp "$UP/scripts/build-asterinas.sh" "$STAGE/scripts/"
# A Windows checkout with core.autocrlf can give patches CRLF line endings,
# which `git apply` refuses, so stage copies without the CR.
for p in "$UP"/builder/asterinas-patches/*.patch "$ROOT"/builder/asterinas-patches/*.patch; do
  tr -d '\r' < "$p" > "$STAGE/builder/asterinas-patches/${p##*/}"
done
# Upstream cleans only kernel/, ostd/ and the Cargo files between runs, but its
# patch 0002 also adds a file under test/: a second run then fails with
# "already exists in working directory". Reset the whole checkout first
# (ignored files such as target/ stay, so the build cache survives).
if [ -d "$BUILD/asterinas-src/.git" ]; then
  git -C "$BUILD/asterinas-src" checkout -q -- . && git -C "$BUILD/asterinas-src" clean -fdq
fi
exec "$STAGE/scripts/build-asterinas.sh" "$@"
