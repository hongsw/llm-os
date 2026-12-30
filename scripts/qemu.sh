#!/usr/bin/env bash
# qemu.sh <qemu-system-x86_64 arguments...>
# Runs the host's qemu-system-x86_64, or, when there is none, the same binary
# from the llmos-qemu Docker image (builder/qemu.Dockerfile) with /dev/kvm and
# host networking, so -netdev user,hostfwd=... binds on the host either way.
# LLMOS_QEMU_DOCKER=1: always the image; LLMOS_QEMU_IMAGE: another one, made
# from it (scripts/sound-test.py).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ -z "${LLMOS_QEMU_DOCKER:-}" ] && command -v qemu-system-x86_64 >/dev/null; then
  exec qemu-system-x86_64 "$@"
fi
docker image inspect llmos-qemu >/dev/null 2>&1 || docker build -q -t llmos-qemu -f "$ROOT/builder/qemu.Dockerfile" "$ROOT/builder" >/dev/null
kvm=(); [ -w /dev/kvm ] && kvm=(--device /dev/kvm)
tty=(); [ -t 0 ] && tty=(-t)
# The repository is mounted at its own path, and so is the current directory
# when it lies outside (booting an image built somewhere else).
vols=(-v "$ROOT":"$ROOT"); case "$PWD/" in "$ROOT"/*) ;; *) vols+=(-v "$PWD":"$PWD") ;; esac
exec docker run --rm -i "${tty[@]}" --name "${LLMOS_QEMU_NAME:-llmos-qemu-$$}" "${kvm[@]}" --network host -e SOUND_TEST \
  "${vols[@]}" -w "$PWD" "${LLMOS_QEMU_IMAGE:-llmos-qemu}" qemu-system-x86_64 "$@"
