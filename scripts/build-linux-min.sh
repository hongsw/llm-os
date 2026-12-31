#!/usr/bin/env bash
# build-linux-min.sh [build-dir]
#
# Builds a minimal Linux kernel for the llm-os initramfs (no modules, no
# userland): `make tinyconfig` + builder/linux-min/llmos.config. Output is a
# bzImage that QEMU boots with -kernel (KERNEL=linux-min in scripts/run.sh) and
# GRUB/UEFI can load directly. This is a comparison candidate only; the default
# kernel stays Asterinas (docs/no-asterinas.md).
#
# Environment: LINUX_VERSION (default 6.18.68, longterm), JOBS (default 6),
# SOUND=1 (adds builder/linux-min/sound.config; the kernel is then
# vmlinuz-min-sound, KERNEL=linux-min-sound in scripts/run.sh).
# WITHOUT="CONFIG_X ..." and OUT=<file> build one that lacks something, for
# scripts/confine-test.py, and leave $BUILD/vmlinuz-min alone.
# Needs Docker and network access to cdn.kernel.org.
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD=${1:-${BUILD:-build}}
VER=${LINUX_VERSION:-6.18.68}
JOBS=${JOBS:-6}
WITHOUT=${WITHOUT:-}
FRAGMENTS=(builder/linux-min/llmos.config); NAME=vmlinuz-min
if [ "${SOUND:-}" = 1 ]; then FRAGMENTS+=(builder/linux-min/sound.config); NAME=vmlinuz-min-sound; fi
OUT=${OUT:-$BUILD/$NAME}
SRC=$BUILD/linux-min/linux-$VER
mkdir -p "$BUILD/linux-min"
if [ ! -d "$SRC" ]; then
  curl -fsSL -o "$BUILD/linux-min/linux-$VER.tar.xz" \
    "https://cdn.kernel.org/pub/linux/kernel/v${VER%%.*}.x/linux-$VER.tar.xz"
  tar -C "$BUILD/linux-min" -xf "$BUILD/linux-min/linux-$VER.tar.xz"
fi
cat "${FRAGMENTS[@]}" > "$SRC/llmos.config"
for o in $WITHOUT; do sed -i "/^$o=/d" "$SRC/llmos.config"; echo "# $o is not set" >> "$SRC/llmos.config"; done
docker image inspect llmos-kbuild >/dev/null 2>&1 || docker build -q -t llmos-kbuild - <<'EOF' >/dev/null
FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
      gcc make flex bison bc libelf-dev libssl-dev perl python3 xz-utils cpio kmod \
    && rm -rf /var/lib/apt/lists/*
EOF
docker run --rm -u "$(id -u):$(id -g)" -v "$(pwd)/$SRC:/src" -w /src llmos-kbuild sh -c "
  set -e
  make -s tinyconfig
  scripts/kconfig/merge_config.sh -m .config llmos.config >/dev/null
  make -s olddefconfig
  make -s -j$JOBS bzImage
"
cp "$SRC/arch/x86/boot/bzImage" "$OUT"
cp "$SRC/.config" "$OUT.config"
echo "linux $VER minimal${WITHOUT:+ without $WITHOUT}" > "$OUT.version"
# Report options from the fragments that olddefconfig dropped (missing deps).
grep -hE '^CONFIG_[A-Z0-9_]+=y' "${FRAGMENTS[@]}" | while read -r l; do
  case " $WITHOUT " in *" ${l%=y} "*) continue ;; esac
  grep -qx "$l" "$OUT.config" || echo "warning: not set: $l" >&2
done
ls -l "$OUT"
