#!/usr/bin/env bash
# run-riscv64.sh [extra kernel command-line arguments...]
#
# Boots build/riscv64/initramfs.cpio.gz on Asterinas under qemu-system-riscv64
# -M virt (TCG: there is no KVM for riscv64 guests on an x86-64 host).
# Serial console on stdio (Ctrl-a x quits). Built by scripts/build-riscv64.sh.
# The image has no inference engine: boot it as a gateway, e.g.
#   scripts/run-riscv64.sh llmos.upstream=http://10.0.2.2:8282/v1 llmos.upstream_model=decision
# Environment:
#   MEM=1G  SMP=2            guest memory and harts
#   CPU=rv64,svpbmt=true,zkr=true  QEMU -cpu (Asterinas upstream's choice)
#   HTTP_PORT=18080          host port forwarded to the guest's 8080
#   API_KEY=... | NO_KEY=1   the network API's key, or none (open); neither: the
#                            machine's own key (scripts/key-args.sh)
#   DISPLAY_DEV=ramfb|none   ramfb: 800x600 framebuffer (kernel patch 9101);
#                            the window only appears with GUI=1
#   GUI=1                    open a QEMU window instead of -display none
#   MONITOR=<port>           QEMU monitor on 127.0.0.1:<port> (e.g. screendump)
#   BUILD=build/riscv64
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT"
BUILD=${BUILD:-build/riscv64}
. scripts/key-args.sh; KEY_ARGS=$(key_args "$@")
MEM=${MEM:-1G}; SMP=${SMP:-2}; HTTP_PORT=${HTTP_PORT:-18080}
DISPLAY_DEV=${DISPLAY_DEV:-ramfb}
KIMG=$BUILD/asterinas/aster-riscv64.elf
for f in "$KIMG" "$BUILD/initramfs.cpio.gz"; do
  [ -s "$f" ] || { echo "missing $f: run scripts/build-riscv64.sh" >&2; exit 1; }
done

args=(-machine virt -global virtio-mmio.force-legacy=false -cpu "${CPU:-rv64,svpbmt=true,zkr=true}" -smp "$SMP" -m "$MEM" -no-reboot
  -netdev "user,id=n0,hostfwd=tcp:${HTTP_BIND:-127.0.0.1}:$HTTP_PORT-:8080"
  -device virtio-net-device,netdev=n0
  -kernel "$KIMG" -initrd "$BUILD/initramfs.cpio.gz"
  -append "console=ttyS0 loglevel=${KLOG:-error} ip=dhcp uniapp.mode=${MODE:-app} $KEY_ARGS $*")
# QEMU prints that it cannot find vgabios-ramfb.bin: that option ROM is for
# x86 firmware and is not used on riscv64.
[ "$DISPLAY_DEV" = ramfb ] && args+=(-device ramfb)
[ -n "${PCAP:-}" ] && args+=(-object "filter-dump,id=f0,netdev=n0,file=$PCAP")
if [ -n "${GUI:-}" ]; then args+=(-serial mon:stdio); else args+=(-nographic); fi
[ -n "${MONITOR:-}" ] && args+=(-monitor "tcp:127.0.0.1:$MONITOR,server,nowait")

if [ -z "${LLMOS_QEMU_DOCKER:-}" ] && command -v qemu-system-riscv64 >/dev/null; then
  exec qemu-system-riscv64 "${args[@]}"
fi
docker image inspect llmos-qemu-riscv64 >/dev/null 2>&1 || \
  docker build -q -t llmos-qemu-riscv64 -f builder/qemu-riscv64.Dockerfile builder >/dev/null
tty=(); [ -t 0 ] && tty=(-t)
vols=(-v "$ROOT":"$ROOT")
exec docker run --rm -i "${tty[@]}" --name "${LLMOS_QEMU_NAME:-llmos-qemu-rv-$$}" --network host \
  "${vols[@]}" -w "$ROOT" llmos-qemu-riscv64 qemu-system-riscv64 "${args[@]}"
