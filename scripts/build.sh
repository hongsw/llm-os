#!/usr/bin/env bash
# build.sh [images|beam|release|initramfs|kernel-linux|kernel-asterinas|all]
#
# Builds the llm-os image on an x86-64 Linux host with Docker (buildx).
#   images            the two upstream base stages (slow once: ~15 min cold)
#   beam              NIF + relinked beam.smp only                -> build/beam
#   release           NIF + relinked beam.smp + mix release  -> build/out, build/rootfs
#   initramfs         build/initramfs.cpio.gz
#   kernel-linux      stock Linux reference kernel            -> build/vmlinux-m0
#   kernel-asterinas  Asterinas + upstream patches            -> build/asterinas/aster-nix-osdk-bin
#   all               everything above (default)
#
# Environment: NIF_FEATURES (default "llm llama"; "" builds the add/echo NIF only),
# NIF_TARGET_CPU (default x86-64-v3), JOBS (default 8), BUILD (default build),
# UI (default flutter: the Flutter GUI under /opt/flutter, docs/flutter-ui.md,
# shown whenever there is a framebuffer unless the kernel command line says
# llmos.ui=console; UI=none leaves it out and the text console is the screen),
# APPS (a directory of app packages from scripts/build-app.sh, copied to
# /opt/apps in the image; docs/apps/README.md. Apps can also come on the data
# volume instead: scripts/mkmodel-volume.sh with APPS=),
# SOUND (1: the sound process under /opt/sound, for test images only until
# apps are isolated: docs/device-connections.ko.md section 12. It needs the
# kernel of SOUND=1 scripts/build-linux-min.sh).
# BEAM (a directory from `build.sh beam`, made from the same native/ and
# builder/Dockerfile: used as it is instead of building the NIF again).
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

beam() {
  docker image inspect llmos-otp-cross >/dev/null 2>&1 || images
  rm -rf "$BUILD/beam"; mkdir -p "$BUILD"
  docker buildx build --target beam --output "type=local,dest=$BUILD/beam" \
    --build-arg NIF_FEATURES="$NIF_FEATURES" --build-arg NIF_TARGET_CPU="$NIF_TARGET_CPU" \
    --build-arg JOBS="$JOBS" -f builder/Dockerfile .
}

release() {
  local need=(llmos-otp-cross llmos-elixir) ctx=()
  if [ -n "${BEAM:-}" ]; then
    [ -s "$BEAM/beam.smp" ] || { echo "BEAM=$BEAM has no beam.smp" >&2; exit 1; }
    need=(llmos-elixir)
    # buildx looks up every base image of the Dockerfile, used or not.
    ctx=(--build-context "beam=$BEAM" --build-arg OTP_CROSS_IMAGE=scratch)
  fi
  docker image inspect "${need[@]}" >/dev/null 2>&1 || images
  rm -rf "$BUILD/out" "$BUILD/rootfs"; mkdir -p "$BUILD"
  docker buildx build --target out --output "type=local,dest=$BUILD/out" ${ctx[@]+"${ctx[@]}"} \
    --build-arg NIF_FEATURES="$NIF_FEATURES" --build-arg NIF_TARGET_CPU="$NIF_TARGET_CPU" \
    --build-arg JOBS="$JOBS" -f builder/Dockerfile .
  "$UP/scripts/assemble-rootfs.sh" "$BUILD/out" "$BUILD/rootfs"
  # Added after upstream's check, which allows no ELF files but its own.
  install -D -m 755 "$BUILD/out/confine" "$BUILD/rootfs/opt/llmos/confine"
  if [ "${UI:-flutter}" = flutter ]; then
    [ -x "$BUILD/flutter-ui/opt/flutter/flutter_fb" ] || scripts/build-flutter-ui.sh
    cp -a "$BUILD/flutter-ui/opt" "$BUILD/rootfs/"
    echo "rootfs: + /opt/flutter $(du -sh "$BUILD/rootfs/opt/flutter" | cut -f1)"
  fi
  if [ -n "${APPS:-}" ]; then
    mkdir -p "$BUILD/rootfs/opt/apps" && cp -a "$APPS"/. "$BUILD/rootfs/opt/apps/"
    echo "rootfs: + /opt/apps $(ls "$BUILD/rootfs/opt/apps" | tr '\n' ' ')$(du -sh "$BUILD/rootfs/opt/apps" | cut -f1)"
  fi
  if [ "${SOUND:-}" = 1 ]; then sound; fi
}

# One static program, and the empty directory it locks itself in.
sound() {
  local out="$BUILD/rootfs/opt/sound"
  mkdir -p "$out/empty"
  docker run --rm -u "$(id -u):$(id -g)" -v "$(pwd)/native/llmos_sound:/sound:ro" -v "$(cd "$out" && pwd):/out" llmos-otp-cross \
    clang --target=x86_64-alpine-linux-musl --sysroot=/sysroot -fuse-ld=lld -static -s -Os -Wall -Wextra -Werror \
      -o /out/llmos_sound /sound/llmos_sound.c -lm
  chmod 555 "$out/empty"
  echo "rootfs: + /opt/sound $(stat -c %s "$out/llmos_sound") bytes"
}

initramfs() {
  [ -x "$BUILD/rootfs/init" ] || release
  "$UP/scripts/mkinitramfs.sh" "$BUILD/rootfs" "$BUILD/initramfs.cpio.gz"
  ls -l "$BUILD/initramfs.cpio.gz"
}

kernel_linux() { "$UP/scripts/fetch-m0-kernel.sh" "$BUILD"; }

kernel_asterinas() {
  [ -s "$BUILD/initramfs.cpio.gz" ] || initramfs
  mkdir -p "$BUILD"
  scripts/build-asterinas.sh "$ASTERINAS_REF" "$(pwd)/$BUILD/initramfs.cpio.gz" "$(pwd)/$BUILD"
}

case "${1:-all}" in
  images) images ;;
  beam) beam ;;
  release) release ;;
  initramfs) release; initramfs ;;
  kernel-linux) kernel_linux ;;
  kernel-asterinas) kernel_asterinas ;;
  all) release; initramfs; kernel_linux; kernel_asterinas ;;
  *) sed -n '2,13p' "$0"; exit 2 ;;
esac
