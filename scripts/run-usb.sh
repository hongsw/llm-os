#!/usr/bin/env bash
# run-usb.sh [image]          (default build/usb/llmos-usb.iso)
#
# Boots the scripts/mkusb.sh image the way a PC boots a USB stick: the image is
# a usb-storage device on an xHCI controller and the firmware picks it, with
# no -kernel/-initrd. Serial console on stdio (Ctrl-a x quits).
#   FIRMWARE=uefi|bios   default uefi (OVMF from the host or the llmos-qemu image)
#   MEM=3G SMP=3 HTTP_PORT=18080 BUILD=build
#   QEMU_EXTRA="..."     more QEMU arguments (e.g. a -monitor socket for screendump)
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD=${BUILD:-build}; IMG=${1:-$BUILD/usb/llmos-usb.iso}
FIRMWARE=${FIRMWARE:-uefi}; MEM=${MEM:-3G}; SMP=${SMP:-3}; HTTP_PORT=${HTTP_PORT:-18080}
ACCEL=${ACCEL:-$([ -w /dev/kvm ] && echo kvm || echo tcg)}
CPU=${CPU:-$([ "$ACCEL" = kvm ] && echo host,+x2apic || echo Haswell-v4,+x2apic)}
[ -s "$IMG" ] || { echo "missing $IMG: run scripts/mkusb.sh" >&2; exit 1; }

FW=()
if [ "$FIRMWARE" = uefi ]; then
  # Debian/Ubuntu name; the same path exists in the llmos-qemu image.
  CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}; VARS_SRC=${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
  VARS=$BUILD/usb/ovmf-vars.fd
  if [ ! -s "$VARS" ]; then
    if [ -s "$VARS_SRC" ]; then cp "$VARS_SRC" "$VARS"
    else docker run --rm -v "$(pwd)/$BUILD/usb":/o llmos-qemu cp "$VARS_SRC" /o/ovmf-vars.fd; fi
  fi
  FW=(-drive "if=pflash,format=raw,readonly=on,file=$CODE" -drive "if=pflash,format=raw,file=$VARS")
fi

exec scripts/qemu.sh \
  -machine "q35,kernel-irqchip=split,accel=$ACCEL" -cpu "$CPU" -smp "$SMP" -m "$MEM" \
  "${FW[@]}" -nographic -no-reboot \
  -device qemu-xhci,id=xhci \
  -drive "if=none,id=stick,format=raw,readonly=on,file=$IMG" \
  -device usb-storage,bus=xhci.0,drive=stick,bootindex=0 \
  -netdev "user,id=n0,hostfwd=tcp:${HTTP_BIND:-127.0.0.1}:$HTTP_PORT-:8080" \
  -device virtio-net-pci,netdev=n0,disable-legacy=on,disable-modern=off,romfile= \
  -device virtio-rng-pci,disable-legacy=on,disable-modern=off \
  -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
  ${QEMU_EXTRA:-}
