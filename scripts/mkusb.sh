#!/usr/bin/env bash
# mkusb.sh [out.iso]          (default build/usb/llmos-usb.iso)
#
# Builds one hybrid GRUB image for a USB stick that boots on both UEFI and
# legacy BIOS (grub-mkrescue with the x86_64-efi and i386-pc platforms). Write
# it to a whole USB device as is (dd, Rufus "DD image" mode); it also boots as
# an optical disc. The VirtualBox path (scripts/run-virtualbox.ps1, BIOS-only
# boot.iso) is separate and unchanged.
#
# Asterinas has no USB mass-storage (or xHCI) driver, so once the kernel runs
# it cannot read the stick it booted from. GRUB loads everything into memory
# first. A model therefore cannot sit in a partition on the stick: with MODEL
# set, the GGUF is added to a copy of the initramfs under /models and the
# kernel is pointed at it with llmos.models_dir=/models.
#
# Environment:
#   BUILD=build
#   KERNEL=$BUILD/asterinas/aster-nix-osdk-bin   Asterinas Multiboot2 ELF
#   INITRAMFS=$BUILD/initramfs.cpio.gz
#   MODEL=$BUILD/models/qwen2.5-0.5b-instruct-q4_k_m.gguf   ("" = no model;
#                                                 only the gateway entry works)
#   THREADS=1                                     llmos.threads for built-in. With 2 and the Flutter
#                                                 screen, a third to a half of boots stall
#                                                 (docs/gates/release-0.4-image.md)
#   UPSTREAM=http://192.168.0.10:8282/v1          gateway entry's llmos.upstream
#   UPSTREAM_MODEL=decision                       gateway entry's llmos.upstream_model
#   API_KEY=                                      llmos.api_key. Empty: llmos.api_key_auto=1, the
#                                                 machine makes a key and shows it on its own
#                                                 screen only (docs/first-boot-key.ko.md); one
#                                                 without a screen needs API_KEY=
#   NO_KEY=                                       1: llmos.api_key_auto=0, no key at all, the
#                                                 network API is open to everybody on the network
#                                                 (neither word is added when EXTRA has an
#                                                 llmos.api_key* of its own)
#   DATA=off                                      uniapp.data=; with DATA=auto and no MODEL
#                                                 the first entry runs whatever the attached
#                                                 data disk (NVMe/virtio, /data/models) holds,
#                                                 like VirtualBox's boot.iso, and the console's
#                                                 first screen asks how to answer
#   EXTRA=                                        more kernel command-line words
#   TIMEOUT=5                                     GRUB menu timeout, seconds
#   DEFAULT=0                                     entry booted on timeout (0 built-in,
#                                                 1 built-in selftest, 2 gateway, 3 gateway
#                                                 selftest; without MODEL: 0 gateway, 1 selftest)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BUILD=${BUILD:-$ROOT/build}
KERNEL=${KERNEL:-$BUILD/asterinas/aster-nix-osdk-bin}
INITRAMFS=${INITRAMFS:-$BUILD/initramfs.cpio.gz}
MODEL=${MODEL-$BUILD/models/qwen2.5-0.5b-instruct-q4_k_m.gguf}
THREADS=${THREADS:-1}
UPSTREAM=${UPSTREAM:-http://192.168.0.10:8282/v1}
UPSTREAM_MODEL=${UPSTREAM_MODEL:-decision}
API_KEY=${API_KEY:-}
NO_KEY=${NO_KEY:-}
EXTRA=${EXTRA:-}
case "${API_KEY:+key}:$NO_KEY: $EXTRA" in
  key:1:*) echo "API_KEY= and NO_KEY=1 are both set: give one of them" >&2; exit 1 ;;
  key:*) KEY="llmos.api_key=$API_KEY" ;;
  :1:*) KEY="llmos.api_key_auto=0"
        echo "WARNING: NO_KEY=1: anybody on the machine's network can use its API without a key" >&2 ;;
  *" llmos.api_key"*) KEY= ;;
  *) KEY="llmos.api_key_auto=1" ;;
esac
DATA=${DATA:-off}
TIMEOUT=${TIMEOUT:-5}
DEFAULT=${DEFAULT:-0}
OUT=${1:-$BUILD/usb/llmos-usb.iso}

for f in "$KERNEL" "$INITRAMFS"; do [ -s "$f" ] || { echo "missing $f: run scripts/build.sh" >&2; exit 1; }; done
[ -z "$MODEL" ] || [ -s "$MODEL" ] || { echo "missing $MODEL: run scripts/fetch-model.sh 0.5b" >&2; exit 1; }

mkdir -p "$(dirname "$OUT")"; OUTDIR=$(cd "$(dirname "$OUT")" && pwd); NAME=$(basename "$OUT")
STAGE=$OUTDIR/.mkusb-stage; rm -rf "$STAGE"; mkdir -p "$STAGE/iso/boot/grub" "$STAGE/models"

# GRUB's multiboot2 loader wants EM_X86_64; the OSDK binary says EM_386 (3).
# Same fix as run-virtualbox.ps1: patch bytes 18-19 to 62.
cp "$KERNEL" "$STAGE/iso/kernel"
case $(od -An -tu2 -j18 -N2 "$STAGE/iso/kernel" | tr -d ' ') in
  3) printf '\076\000' | dd of="$STAGE/iso/kernel" bs=1 seek=18 conv=notrunc status=none ;;
  62) ;;
  *) echo "unexpected ELF e_machine in $KERNEL" >&2; exit 1 ;;
esac
cp "$INITRAMFS" "$STAGE/initramfs.in.cpio.gz"
[ -z "$MODEL" ] || cp "$MODEL" "$STAGE/models/"

BASE="console=ttyS0 earlycon loglevel=error ip=dhcp uniapp.mode=app $KEY $EXTRA"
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
  entry() { cat <<EOF
menuentry '$1' {
    set gfxpayload=800x600x32,auto
    echo 'Loading kernel and initramfs...'
    multiboot2 /kernel $BASE uniapp.data=$DATA $2
    module2 --nounzip /initramfs.cpio.gz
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
