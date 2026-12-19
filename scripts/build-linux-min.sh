#!/usr/bin/env bash
# build-linux-min.sh [build-dir]
#
# Builds a minimal Linux kernel for the llm-os initramfs (no modules, no
# userland): `make tinyconfig` + builder/linux-min/llmos.config. Output is a
# bzImage that QEMU boots with -kernel (KERNEL=linux-min in scripts/run.sh) and
# GRUB/UEFI can load directly. This is the default kernel (scripts/build.sh
# kernel-linux-min, part of `all`); Asterinas is the optional one
# (docs/no-asterinas.md).
#
# Environment: LINUX_VERSION (default 6.18.68, longterm), JOBS (default 6).
# Needs Docker and network access to cdn.kernel.org.
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD=${1:-${BUILD:-build}}
VER=${LINUX_VERSION:-6.18.68}
JOBS=${JOBS:-6}
SRC=$BUILD/linux-min/linux-$VER
mkdir -p "$BUILD/linux-min"
if [ ! -d "$SRC" ]; then
  curl -fsSL -o "$BUILD/linux-min/linux-$VER.tar.xz" \
    "https://cdn.kernel.org/pub/linux/kernel/v${VER%%.*}.x/linux-$VER.tar.xz"
  tar -C "$BUILD/linux-min" -xf "$BUILD/linux-min/linux-$VER.tar.xz"
fi
cp builder/linux-min/llmos.config "$SRC/llmos.config"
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
cp "$SRC/arch/x86/boot/bzImage" "$BUILD/vmlinuz-min"
cp "$SRC/.config" "$BUILD/vmlinuz-min.config"
echo "linux $VER minimal" > "$BUILD/vmlinuz-min.version"
# Report options from llmos.config that olddefconfig dropped (missing deps).
grep -E '^CONFIG_[A-Z0-9_]+=y' builder/linux-min/llmos.config | while read -r l; do
  grep -qx "$l" "$BUILD/vmlinuz-min.config" || echo "warning: not set: $l" >&2
done
ls -l "$BUILD/vmlinuz-min"
