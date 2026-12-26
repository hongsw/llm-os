#!/usr/bin/env bash
# mkusb.sh [out.iso]          (default build/usb/llmos-usb.iso)
#
# Builds one hybrid GRUB image for a USB stick that boots on both UEFI and
# legacy BIOS (grub-mkrescue with the x86_64-efi and i386-pc platforms). Write
# it to a whole USB device as is (dd, Rufus "DD image" mode); it also boots as
# an optical disc. The VirtualBox path (scripts/run-virtualbox.ps1, BIOS-only
# boot.iso) is separate.
#
# The kernel is linux-min (scripts/build-linux-min.sh, a bzImage loaded with
# GRUB's `linux`/`initrd`) unless KERNEL names the Asterinas Multiboot2 ELF,
# which is loaded with `multiboot2`/`module2`. The kind is read from the file.
#
# GRUB loads everything into memory first. Asterinas has no USB mass-storage
# (or xHCI) driver, so once it runs it cannot read the stick it booted from;
# the model therefore goes into the initramfs: with MODEL set, the GGUF is
# added to a copy of the initramfs under /models and the kernel is pointed at
# it with llmos.models_dir=/models. linux-min does the same, for one image
# that works with either kernel.
#
# Environment:
#   BUILD=build
#   KERNEL=$BUILD/vmlinuz-min                    linux-min bzImage (default), or
#          $BUILD/asterinas/aster-nix-osdk-bin   Asterinas Multiboot2 ELF
#   INITRAMFS=$BUILD/initramfs.cpio.gz
#   MODEL=$BUILD/models/qwen2.5-0.5b-instruct-q4_k_m.gguf   ("" = no model;
#                                                 only the gateway entry works)
#   THREADS=1                                     llmos.threads for built-in. With 2 and the Flutter
#                                                 screen, a third to a half of boots stall
#                                                 (docs/gates/release-0.4-image.md)
#   UPSTREAM=http://192.168.0.10:8282/v1          gateway entry's llmos.upstream
#   UPSTREAM_MODEL=decision                       gateway entry's llmos.upstream_model
#   API_KEY=                                      llmos.api_key (empty: none)
#   DATA=off                                      uniapp.data=; with DATA=auto and no MODEL
#                                                 the first entry runs whatever the attached
#                                                 data disk (NVMe/virtio, /data/models) holds,
#                                                 like VirtualBox's boot.iso, and the console's
#                                                 first screen asks how to answer
#   EXTRA=                                        more kernel command-line words
#   CONSOLE="console=tty0 console=ttyS0"          linux-min only; the last one is
#                                                 /dev/console, where the LLMOS lines go
#   TIMEOUT=5                                     GRUB menu timeout, seconds
#   DEFAULT=0                                     entry booted on timeout (0 built-in,
#                                                 1 built-in selftest, 2 gateway, 3 gateway
#                                                 selftest, 4 diagnostics on linux-min; without
#                                                 MODEL: 0 gateway, 1 selftest)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BUILD=${BUILD:-$ROOT/build}
KERNEL=${KERNEL:-$BUILD/vmlinuz-min}
INITRAMFS=${INITRAMFS:-$BUILD/initramfs.cpio.gz}
MODEL=${MODEL-$BUILD/models/qwen2.5-0.5b-instruct-q4_k_m.gguf}
THREADS=${THREADS:-1}
UPSTREAM=${UPSTREAM:-http://192.168.0.10:8282/v1}
UPSTREAM_MODEL=${UPSTREAM_MODEL:-decision}
API_KEY=${API_KEY:-}
EXTRA=${EXTRA:-}
DATA=${DATA:-off}
TIMEOUT=${TIMEOUT:-5}
DEFAULT=${DEFAULT:-0}
OUT=${1:-$BUILD/usb/llmos-usb.iso}

for f in "$KERNEL" "$INITRAMFS"; do [ -s "$f" ] || { echo "missing $f: run scripts/build.sh initramfs and scripts/build-linux-min.sh" >&2; exit 1; }; done
[ -z "$MODEL" ] || [ -s "$MODEL" ] || { echo "missing $MODEL: run scripts/fetch-model.sh 0.5b" >&2; exit 1; }

mkdir -p "$(dirname "$OUT")"; OUTDIR=$(cd "$(dirname "$OUT")" && pwd); NAME=$(basename "$OUT")
STAGE=$OUTDIR/.mkusb-stage; rm -rf "$STAGE"; mkdir -p "$STAGE/iso/boot/grub" "$STAGE/models"

cp "$KERNEL" "$STAGE/iso/kernel"
if [ "$(head -c4 "$KERNEL" | od -An -tx1 | tr -d ' ')" = 7f454c46 ]; then
  KIND=asterinas
  # GRUB's multiboot2 loader wants EM_X86_64; the OSDK binary says EM_386 (3).
  # Same fix as run-virtualbox.ps1: patch bytes 18-19 to 62.
  case $(od -An -tu2 -j18 -N2 "$STAGE/iso/kernel" | tr -d ' ') in
    3) printf '\076\000' | dd of="$STAGE/iso/kernel" bs=1 seek=18 conv=notrunc status=none ;;
    62) ;;
    *) echo "unexpected ELF e_machine in $KERNEL" >&2; exit 1 ;;
  esac
elif [ "$(od -An -c -j514 -N4 "$KERNEL" | tr -d ' ')" = HdrS ]; then
  KIND=linux
else
  echo "$KERNEL is neither an ELF (Asterinas) nor a bzImage (linux-min)" >&2; exit 1
fi
cp "$INITRAMFS" "$STAGE/initramfs.in.cpio.gz"
[ -z "$MODEL" ] || cp "$MODEL" "$STAGE/models/"

KEY=; [ -z "$API_KEY" ] || KEY="llmos.api_key=$API_KEY"
# linux-min: the kernel log goes to the screen and the serial port (the last
# console= is /dev/console); /init does DHCP itself, like on Asterinas.
case $KIND in
  asterinas) BASE="console=ttyS0 earlycon loglevel=error ip=dhcp uniapp.mode=app $KEY $EXTRA" ;;
  linux) BASE="${CONSOLE:-console=tty0 console=ttyS0} quiet loglevel=3 rdinit=/init ip=dhcp uniapp.mode=app $KEY $EXTRA" ;;
esac
{
  cat <<EOF
serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console
set timeout=$TIMEOUT
set default=$DEFAULT
insmod all_video
EOF
  # entry <title> <kernel arguments>
  entry() {
    if [ $KIND = asterinas ]; then
      LOAD="multiboot2 /kernel $BASE uniapp.data=$DATA $2
    module2 --nounzip /initramfs.cpio.gz"
    else
      LOAD="linux /kernel $BASE uniapp.data=$DATA $2
    initrd /initramfs.cpio.gz"
    fi
    cat <<EOF
menuentry '$1' {
    set gfxpayload=800x600x32,auto
    echo 'Loading kernel ($KIND) and initramfs...'
    $LOAD
    boot
}
EOF
  }
  # The selftest entries run one generation right after start-up and print
  # its timings with the guest uptime; patch 9006 mirrors that to the screen,
  # which is how a machine with no serial port and no working NIC is timed.
  B="llmos.models_dir=/models llmos.threads=$THREADS"
  G="llmos.upstream=$UPSTREAM llmos.upstream_model=$UPSTREAM_MODEL"
  if [ -n "$MODEL" ]; then
    entry "llm-os built-in $(basename "$MODEL")" "$B"
    entry "llm-os built-in, selftest on screen" "$B llmos.selftest=1 llmos.selftest_tokens=32"
  elif [ "$DATA" != off ]; then
    entry "llm-os (data disk; the console asks)" "llmos.threads=$THREADS"
  fi
  entry "llm-os gateway -> $UPSTREAM" "$G"
  entry "llm-os gateway, selftest on screen" "$G llmos.selftest=1 llmos.selftest_tokens=32"
  # linux-min only: no Flutter screen and no text console, every kernel message
  # on the screen (PCI IDs, NIC link, USB devices and input devices as they
  # attach), /init's DHCP line, the selftest and LLMOS hw_* device lists
  # (llmos.hwinfo=1, LlmOs.HwInfo) that stay on the screen. For checking new hardware
  # with a camera when there is no serial port. Without API_KEY= it gets a key
  # nobody knows: nothing here needs the network API, so it stays shut, and no
  # first-boot key page covers the lists.
  if [ $KIND = linux ] && [ -n "$MODEL" ]; then
    SHUT=; [ -n "$API_KEY" ] || [ "${NO_KEY:-}" = 1 ] || SHUT="llmos.api_key=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    entry "llm-os diagnostics: kernel device log on screen, selftest" \
      "$B $SHUT ignore_loglevel llmos.ui=off llmos.console=off llmos.hwinfo=1 llmos.selftest=1 llmos.selftest_tokens=32"
  fi
  echo "menuentry 'Firmware setup (UEFI only)' { fwsetup }"
} > "$STAGE/iso/boot/grub/grub.cfg"

docker run --rm --platform linux/amd64 -v "$STAGE":/w alpine:3.22 sh -ec '
  apk add --no-cache grub grub-bios grub-efi xorriso mtools cpio gzip >/dev/null 2>&1
  if ls /w/models/*.gguf >/dev/null 2>&1; then
    # Unpack, add /models, repack as newc like upstream mkinitramfs.sh, but with
    # gzip -1: the GGUF barely compresses and -9 only costs time.
    mkdir /r && cd /r && gzip -dc /w/initramfs.in.cpio.gz | cpio -idm --quiet
    mkdir -p models && cp /w/models/*.gguf models/
    find . | sort | cpio --quiet -o -H newc -R 0:0 | gzip -1n > /w/iso/initramfs.cpio.gz
  else
    cp /w/initramfs.in.cpio.gz /w/iso/initramfs.cpio.gz
  fi
  grub-mkrescue -o /w/out.iso /w/iso -- -volid LLMOS >/tmp/mkrescue.log 2>&1 || { cat /tmp/mkrescue.log; exit 1; }
  chown -R '"$(id -u):$(id -g)"' /w'
mv "$STAGE/out.iso" "$OUTDIR/$NAME"; rm -rf "$STAGE"
ls -l "$OUTDIR/$NAME"; sha256sum "$OUTDIR/$NAME" 2>/dev/null || shasum -a 256 "$OUTDIR/$NAME"
