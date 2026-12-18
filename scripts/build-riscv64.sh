#!/usr/bin/env bash
# build-riscv64.sh [userland|initramfs|kernel|all]
#
# Builds the riscv64 gateway image (QEMU `virt`) on an x86-64 Linux host with
# Docker. Output in build/riscv64/ (BUILD):
#   userland   builder/riscv64.Dockerfile -> out/ (static riscv64 beam.smp, release, /init)
#   initramfs  rootfs/ and initramfs.cpio.gz
#   kernel     Asterinas for riscv64 -> asterinas/aster-riscv64.elf
#   all        everything (default)
#
# The x86-64 build (scripts/build.sh) is separate and unchanged. Both use the
# same Asterinas commit (ASTERINAS_REF in the upstream Makefile) and the same
# patches, except the x86-only ones listed in X86_ONLY below; RISC-V-only
# patches are in builder/asterinas-patches/riscv64/.
# llama.cpp/candle are not built (NIF_FEATURES=""): gateway mode only.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT"
UP=upstream/elixir_unikernel
BUILD=${BUILD:-build/riscv64}; JOBS=${JOBS:-8}
pin() { sed -n "s/^$1 *?= *//p" "$UP/Makefile" | head -1; }
OTP_TAG=$(pin OTP_TAG); ALPINE=$(pin ALPINE); ASTERINAS_REF=$(pin ASTERINAS_REF)
# Patches left out of the riscv64 kernel:
#   9004  calls the x86 IOAPIC GSI mapping and does not compile for riscv64
#   9007  notifies virtqueues with a 16-bit write (for VirtualBox's PCI notify
#         offsets); QEMU's virtio-mmio ignores any register access that is not
#         32 bits wide, so with it virtio-net on `virt` never transmits
# The other x86-specific ones only touch arch/x86 files or devices `virt` does
# not have, and are applied so both kernels share one patch list.
X86_ONLY="9004-virtio-pci-intx-fallback.patch 9007-virtio-16bit-queue-notify.patch"

userland() {
  docker image inspect llmos-elixir >/dev/null 2>&1 || scripts/build.sh images
  rm -rf "$BUILD/out" "$BUILD/rootfs"; mkdir -p "$BUILD"
  docker buildx build --target out --output "type=local,dest=$BUILD/out" \
    --build-arg OTP_TAG="$OTP_TAG" --build-arg ALPINE_VERSION="$ALPINE" \
    --build-arg JOBS="$JOBS" -f builder/riscv64.Dockerfile .
}

initramfs() {
  [ -x "$BUILD/out/init" ] || userland
  rm -rf "$BUILD/rootfs"
  "$UP/scripts/assemble-rootfs.sh" "$BUILD/out" "$BUILD/rootfs"
  "$UP/scripts/mkinitramfs.sh" "$BUILD/rootfs" "$BUILD/initramfs.cpio.gz"
  ls -l "$BUILD/initramfs.cpio.gz"
}

kernel() {
  [ -s "$BUILD/initramfs.cpio.gz" ] || initramfs
  local src=$BUILD/asterinas-src cache=$BUILD/asterinas-cache
  mkdir -p "$BUILD/asterinas" "$cache/cargo-registry"
  [ -d "$src/.git" ] || git clone --filter=blob:none https://github.com/asterinas/asterinas.git "$src"
  git -C "$src" checkout -q -- . && git -C "$src" clean -fdq
  git -C "$src" fetch -q origin "$ASTERINAS_REF" 2>/dev/null || git -C "$src" fetch -q origin
  git -C "$src" checkout -q --detach "$ASTERINAS_REF"
  echo "asterinas at $(git -C "$src" log -1 --format='%h %ad %s' --date=short)"
  for p in "$UP"/builder/asterinas-patches/*.patch builder/asterinas-patches/*.patch \
           builder/asterinas-patches/riscv64/*.patch; do
    case " $X86_ONLY " in *" ${p##*/} "*) echo "skipped ${p##*/} (x86 only)"; continue ;; esac
    tr -d '\r' < "$p" | git -C "$src" apply - || { echo "error: ${p##*/} does not apply" >&2; exit 1; }
    echo "applied ${p##*/}"
  done
  local image="asterinas/dev:$(cat "$src/DOCKER_IMAGE_VERSION")"
  # Same stack size as upstream's Makefile uses for a riscv64 release build.
  docker run --rm --platform linux/amd64 \
    -v "$(cd "$src" && pwd)":/root/asterinas \
    -v "$(pwd)/$BUILD/initramfs.cpio.gz":/root/initramfs.cpio.gz:ro \
    -v "$(cd "$cache" && pwd)/cargo-registry":/root/.cargo/registry \
    -w /root/asterinas "$image" bash -ec '
      make install_osdk 2>&1 | tail -1
      cd kernel && OSTD_TASK_STACK_SIZE_IN_PAGES=16 cargo osdk build --target-arch riscv64 \
        --scheme riscv --release --initramfs=/root/initramfs.cpio.gz \
        --kcmd-args="console=ttyS0" 2>&1 | tail -5'
  cp "$src/target/osdk/asterinas/asterinas-osdk-bin.elf" "$BUILD/asterinas/aster-riscv64.elf"
  ls -l "$BUILD/asterinas/aster-riscv64.elf"; file "$BUILD/asterinas/aster-riscv64.elf" || true
}

case "${1:-all}" in
  userland) userland ;;
  initramfs) initramfs ;;
  kernel) kernel ;;
  all) userland; initramfs; kernel ;;
  *) sed -n '2,16p' "$0"; exit 2 ;;
esac
