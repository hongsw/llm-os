#!/usr/bin/env bash
# build.sh [images|release|initramfs|kernel-linux-min|kernel-asterinas|kernel-linux|all]
#
# Builds the llm-os image on an x86-64 Linux host with Docker (buildx).
#   images            the two upstream base stages (slow once: ~15 min cold)
#   release           NIF + relinked beam.smp + mix release  -> build/out, build/rootfs
#   initramfs         build/initramfs.cpio.gz
#   kernel-linux-min  default kernel: minimal Linux LTS        -> build/vmlinuz-min
#                     (scripts/build-linux-min.sh, docs/no-asterinas.md)
#   kernel-asterinas  optional: Asterinas + upstream patches  -> build/asterinas/aster-nix-osdk-bin
#   kernel-linux      stock Linux reference kernel (comparison) -> build/vmlinux-m0
#   all               release, initramfs and the default kernel (linux-min)
#
# Environment: NIF_FEATURES (default "llm llama"; "" builds the add/echo NIF only),
# NIF_TARGET_CPU (default x86-64-v3), JOBS (default 8), BUILD (default build),
# UI (default flutter: the Flutter GUI under /opt/flutter, docs/flutter-ui.md,
# shown whenever there is a framebuffer unless the kernel command line says
# llmos.ui=console; UI=none leaves it out and the text console is the screen),
# APPS (a directory of app packages from scripts/build-app.sh, copied to
# /opt/apps in the image; docs/apps/README.md. Apps can also come on the data
# volume instead: scripts/mkmodel-volume.sh with APPS=).
set -euo pipefail
cd "$(dirname "$0")/.."
UP=upstream/elixir_unikernel
BUILD=${BUILD:-build}
JOBS=${JOBS:-8}
NIF_FEATURES=${NIF_FEATURES-llm llama}
NIF_TARGET_CPU=${NIF_TARGET_CPU:-x86-64-v3}
# Pins, read from the upstream Makefile so there is one source of truth.
pin() { sed -n "s/^$1 *?= *//p" "$UP/Makefile" | head -1; }
OTP_TAG=$(pin OTP_TAG); ELIXIR_TAG=$(pin ELIXIR_TAG); ALPINE=$(pin ALPINE); ASTERINAS_REF=$(pin ASTERINAS_REF)

[ -f "$UP/Makefile" ] || { echo "run: git submodule update --init" >&2; exit 1; }
[ "$(uname -s)/$(uname -m)" = Linux/x86_64 ] || echo "warning: only tested on an x86-64 Linux host" >&2

images() {
  for stage in otp-cross elixir; do
    docker buildx build --load --target "$stage" -t "llmos-$stage" \
      --build-arg OTP_TAG="$OTP_TAG" --build-arg ELIXIR_TAG="$ELIXIR_TAG" \
      --build-arg ALPINE_VERSION="$ALPINE" --build-arg JOBS="$JOBS" \
      -f "$UP/builder/Dockerfile" "$UP"
  done
}

release() {
  docker image inspect llmos-otp-cross llmos-elixir >/dev/null 2>&1 || images
  rm -rf "$BUILD/out" "$BUILD/rootfs"; mkdir -p "$BUILD"
  docker buildx build --target out --output "type=local,dest=$BUILD/out" \
    --build-arg NIF_FEATURES="$NIF_FEATURES" --build-arg NIF_TARGET_CPU="$NIF_TARGET_CPU" \
    --build-arg JOBS="$JOBS" -f builder/Dockerfile .
  "$UP/scripts/assemble-rootfs.sh" "$BUILD/out" "$BUILD/rootfs"
  # Added after upstream's check, which allows no ELF files but its own.
  if [ "${UI:-flutter}" = flutter ]; then
    [ -x "$BUILD/flutter-ui/opt/flutter/flutter_fb" ] || scripts/build-flutter-ui.sh
    cp -a "$BUILD/flutter-ui/opt" "$BUILD/rootfs/"
    echo "rootfs: + /opt/flutter $(du -sh "$BUILD/rootfs/opt/flutter" | cut -f1)"
  fi
  if [ -n "${APPS:-}" ]; then
    mkdir -p "$BUILD/rootfs/opt/apps" && cp -a "$APPS"/. "$BUILD/rootfs/opt/apps/"
    echo "rootfs: + /opt/apps $(ls "$BUILD/rootfs/opt/apps" | tr '\n' ' ')$(du -sh "$BUILD/rootfs/opt/apps" | cut -f1)"
  fi
}

initramfs() {
  [ -x "$BUILD/rootfs/init" ] || release
  "$UP/scripts/mkinitramfs.sh" "$BUILD/rootfs" "$BUILD/initramfs.cpio.gz"
  ls -l "$BUILD/initramfs.cpio.gz"
}

kernel_linux() { "$UP/scripts/fetch-m0-kernel.sh" "$BUILD"; }

kernel_linux_min() { JOBS=$JOBS scripts/build-linux-min.sh "$BUILD"; }

kernel_asterinas() {
  [ -s "$BUILD/initramfs.cpio.gz" ] || initramfs
  mkdir -p "$BUILD"
  scripts/build-asterinas.sh "$ASTERINAS_REF" "$(pwd)/$BUILD/initramfs.cpio.gz" "$(pwd)/$BUILD"
}

case "${1:-all}" in
  images) images ;;
  release) release ;;
  initramfs) release; initramfs ;;
  kernel-linux-min) kernel_linux_min ;;
  kernel-asterinas) kernel_asterinas ;;
  kernel-linux) kernel_linux ;;
  all) release; initramfs; kernel_linux_min ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
