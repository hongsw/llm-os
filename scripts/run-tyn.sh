#!/usr/bin/env bash
# run-tyn.sh [extra kernel command-line arguments...]
#
# Boots build/tyn/tyn-kernel with build/tyn/module.cpio (scripts/build-tyn.sh)
# under QEMU/KVM. Serial console on stdio. Environment:
#   MEM=3072M  SMP=2   guest memory and vCPUs. The patched Tyn hands out user
#                      memory up to 3 GiB, so the guest needs 3072 MiB below 4 GiB:
#                      -machine pc (q35 keeps only 2 GiB low above 2.75 GiB).
#   HTTP_PORT=18080    host port forwarded to the guest's 8080
#   API_KEY=... | NO_KEY=1   the network API's key, or none (scripts/key-args.sh)
#   BUILD=build
#   QEMU_EXTRA         more QEMU arguments (e.g. -monitor unix:/path,server,nowait)
# Defaults appended after the caller's arguments (LlmOs.Cmdline takes the first
# occurrence, so the caller can override them):
#   llmos.load=read     Tyn's mmap ignores the file descriptor and returns zeroed
#                       anonymous memory, so the model has to be read in.
#   llmos.threads=1     Tyn does not preempt user code; with two llama threads the
#                       ggml barrier spin never yields and warm-up hangs.
# See docs/base-tyn.md.
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/key-args.sh; KEY_ARGS=$(key_args "$@")
BUILD=${BUILD:-build}; MEM=${MEM:-3072M}; SMP=${SMP:-2}; HTTP_PORT=${HTTP_PORT:-18080}
K=$BUILD/tyn/tyn-kernel; M=$BUILD/tyn/module.cpio
[ -s "$K" ] && [ -s "$M" ] || { echo "missing $K or $M: run scripts/build-tyn.sh" >&2; exit 1; }
exec scripts/qemu.sh \
  -machine pc,accel=kvm -cpu host -smp "$SMP" -m "$MEM" \
  -nographic -no-reboot \
  -netdev "user,id=n0,hostfwd=tcp:${HTTP_BIND:-127.0.0.1}:$HTTP_PORT-:8080" \
  -device virtio-net-pci,netdev=n0,disable-legacy=on,disable-modern=off \
  ${QEMU_EXTRA:-} \
  -kernel "$K" -initrd "$M" \
  -append "$KEY_ARGS $* llmos.load=read llmos.threads=1"
