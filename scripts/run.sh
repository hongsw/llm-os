#!/usr/bin/env bash
# run.sh [extra kernel command-line arguments...]
#
# Boots build/initramfs.cpio.gz under QEMU. Serial console on stdio
# (Ctrl-a x quits). Environment:
#   KERNEL=asterinas|linux|linux-min|tyn  default asterinas (linux-min: scripts/build-linux-min.sh;
#                            linux-min-sound: the same with SOUND=1, for tests of sound;
#                            tyn: scripts/run-tyn.sh, its own image and defaults, docs/base-tyn.md)
#   MODE=app|iex             default app
#   MEM=2G  SMP=2            guest memory and vCPUs
#   CPU=host                 QEMU -cpu model (KVM); with TCG a fixed model is used
#   HTTP_PORT=18080          host port forwarded to the guest's 8080
#   API_KEY=... | NO_KEY=1   the network API's key, or none (open); neither: the
#                            machine's own key (scripts/key-args.sh)
#   MODEL_IMG=build/model.raw  ext2 volume with /models/*.gguf; attached and
#                            mounted on /data when the file exists
#   DISK=nvme|virtio         how the volume is attached (default: nvme on
#                            Asterinas, virtio on Linux: the reference Linux
#                            kernel has no NVMe driver; linux-min has both)
#   QEMU_RTC=base=utc        QEMU -rtc (base=localtime imitates VirtualBox's default
#                            local-time hardware clock; scripts/clock-test.py)
#   QEMU_SOUND="-audiodev ..."  the sound card of linux-min-sound (default: HD Audio
#                            that plays to nobody and records silence)
#   BUILD=build
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD=${BUILD:-build}; KERNEL=${KERNEL:-asterinas}; MODE=${MODE:-app}
[ "$KERNEL" = tyn ] && exec scripts/run-tyn.sh "$@"
. scripts/key-args.sh; KEY_ARGS=$(key_args "$@")
MEM=${MEM:-2G}; SMP=${SMP:-2}; HTTP_PORT=${HTTP_PORT:-18080}
MODEL_IMG=${MODEL_IMG-$BUILD/model.raw}
ACCEL=${ACCEL:-$([ -w /dev/kvm ] && echo kvm || echo tcg)}
# Asterinas needs x2APIC; the NIF needs AVX2/FMA. `host` under KVM has both on
# any CPU from the last decade. TCG has no AVX2 host passthrough, so name one.
CPU=${CPU:-$([ "$ACCEL" = kvm ] && echo host,+x2apic || echo Haswell-v4,+x2apic)}

case "$KERNEL" in
  asterinas) KIMG=$BUILD/asterinas/aster-nix-osdk-bin; CMD="console=ttyS0 earlycon loglevel=error ip=dhcp" ;;
  linux)     KIMG=$BUILD/vmlinux-m0;                   CMD="console=ttyS0 quiet loglevel=3 rdinit=/init" ;;
  linux-min) KIMG=$BUILD/vmlinuz-min;                  CMD="console=ttyS0 quiet loglevel=3 rdinit=/init" ;;
  linux-min-sound) KIMG=$BUILD/vmlinuz-min-sound;      CMD="console=ttyS0 quiet loglevel=3 rdinit=/init"
             QEMU_SOUND=${QEMU_SOUND--audiodev none,id=snd0 -device ich9-intel-hda -device hda-duplex,audiodev=snd0} ;;
  *) echo "KERNEL must be asterinas, linux, linux-min or linux-min-sound" >&2; exit 2 ;;
esac
[ -s "$KIMG" ] || { echo "missing $KIMG: run scripts/build.sh" >&2; exit 1; }
[ -s "$BUILD/initramfs.cpio.gz" ] || { echo "missing $BUILD/initramfs.cpio.gz: run scripts/build.sh" >&2; exit 1; }

DATA=()
if [ -n "$MODEL_IMG" ] && [ -s "$MODEL_IMG" ]; then
  DISK=${DISK:-$([ "$KERNEL" = asterinas ] && echo nvme || echo virtio)}
  case "$DISK" in
    nvme)   DEV=(-device nvme,drive=d1,serial=llmos0001) ;;
    virtio) DEV=(-device virtio-blk-pci,drive=d1,disable-legacy=on,disable-modern=off) ;;
    *) echo "DISK must be nvme or virtio" >&2; exit 2 ;;
  esac
  DATA=(-drive "if=none,id=d1,format=raw,file=$MODEL_IMG" "${DEV[@]}")
  CMD="$CMD uniapp.data=auto"
fi

exec scripts/qemu.sh \
  -machine "q35,kernel-irqchip=split,accel=$ACCEL" -cpu "$CPU" -smp "$SMP" -m "$MEM" \
  -nographic -no-reboot \
  -netdev "user,id=n0,hostfwd=tcp:${HTTP_BIND:-127.0.0.1}:$HTTP_PORT-:8080" \
  -device virtio-net-pci,netdev=n0,disable-legacy=on,disable-modern=off \
  -device virtio-rng-pci,disable-legacy=on,disable-modern=off \
  -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
  -rtc "${QEMU_RTC:-base=utc}" \
  "${DATA[@]}" ${QEMU_SOUND:-} \
  -kernel "$KIMG" -initrd "$BUILD/initramfs.cpio.gz" \
  -append "$CMD uniapp.mode=$MODE $KEY_ARGS $*"
