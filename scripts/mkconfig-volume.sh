#!/usr/bin/env bash
# mkconfig-volume.sh <dir> <out.raw>
# Packs <dir> into a small ext2 volume that the guest mounts on /data, for
# settings that should not be on the kernel command line. For gateway mode:
#
#   mkdir -p build/config/llmos && (umask 077; cat > build/config/llmos/upstream_api_key)
#   scripts/mkconfig-volume.sh build/config build/config.raw
#   MODEL_IMG=build/config.raw scripts/run.sh llmos.upstream=https://...
#
# Same ext2 layout as mkmodel-volume.sh (the only one Asterinas mounts). The
# image contains the key in the clear: it is created readable by you only.
set -euo pipefail
SRC=$(cd "$1" && pwd); OUTDIR=$(cd "$(dirname "$2")" && pwd); NAME=$(basename "$2")
docker run --rm --platform linux/amd64 -v "$SRC":/src:ro -v "$OUTDIR":/out alpine:3.22 sh -ec '
  apk add --no-cache e2fsprogs >/dev/null 2>&1
  umask 077; rm -f "/out/$1"; truncate -s 16M "/out/$1"
  mkfs.ext2 -q -F -b 4096 -L llmos-config -O ^dir_index,^resize_inode,^ext_attr -d /src "/out/$1"
  chown "$2" "/out/$1"
' _ "$NAME" "$(id -u):$(id -g)"
echo "config volume: $2 (16 MB, ext2, label llmos-config)"
