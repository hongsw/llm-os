#!/usr/bin/env bash
# mkmodel-volume.sh [models-dir] [out.raw]   (default build/models build/model.raw)
# Packs the model directory into an ext2 volume, files under /models, with the
# only ext2 layout the Asterinas driver mounts (4096-byte blocks, no dir_index,
# resize_inode or ext_attr; same flags as upstream's scripts/mkdata.sh). mkfs
# populates the image itself (-d), so no root and no loop device are needed.
#
# APPS=<dir> also puts the app packages in <dir> (scripts/build-app.sh output,
# one directory per app) under /apps on the volume, where LlmOs.Apps finds
# them (docs/apps/README.md).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=$(cd "${1:-$ROOT/build/models}" && pwd); OUT=${2:-$ROOT/build/model.raw}
LABEL=${LABEL:-llmos-models}
mkdir -p "$(dirname "$OUT")"; OUTDIR=$(cd "$(dirname "$OUT")" && pwd); NAME=$(basename "$OUT")
ls "$SRC"/*.gguf >/dev/null   # tokenizer.json is optional (candle backend only)
# Payload plus 96 MB for metadata, indirect blocks and a little room to write.
MB=$(( $(du -sm "$SRC" | cut -f1) + 96 ))
APPS_MOUNT=()
if [ -n "${APPS:-}" ]; then
  APPS=$(cd "$APPS" && pwd); MB=$(( MB + $(du -sm "$APPS" | cut -f1) ))
  APPS_MOUNT=(-v "$APPS":/apps:ro)
fi
docker run --rm --platform linux/amd64 -v "$SRC":/src:ro "${APPS_MOUNT[@]}" -v "$OUTDIR":/out alpine:3.22 sh -ec '
  # Alpine splits dumpe2fs/debugfs out of e2fsprogs.  The final header check
  # below is part of the safety contract, so install the extra package too.
  apk add --no-cache e2fsprogs e2fsprogs-extra >/dev/null 2>&1
  mkdir -p /stage/models && cp /src/*.gguf /stage/models/
  # Pad each GGUF to a multiple of 4096 bytes. Asterinas ext2 rejects an
  # O_DIRECT read whose length is not block-aligned even at end of file, and
  # llama.cpp then falls back to buffered reads, which fill a page cache that
  # Asterinas never reclaims (docs/asterinas-memory.md). llama.cpp ignores
  # trailing bytes.
  for f in /stage/models/*.gguf; do s=$(stat -c %s "$f"); truncate -s $(( (s + 4095) / 4096 * 4096 )) "$f"; done
  [ ! -f /src/tokenizer.json ] || cp /src/tokenizer.json /stage/models/
  [ ! -d /apps ] || { cp -R /apps /stage/apps && echo "apps: $(ls /stage/apps | tr "\n" " ")"; }
  rm -f "/out/'"$NAME"'"; truncate -s '"$MB"'M "/out/'"$NAME"'"
  mkfs.ext2 -q -F -b 4096 -L '"$LABEL"' -O ^dir_index,^resize_inode,^ext_attr -d /stage "/out/'"$NAME"'"
  chown '"$(id -u):$(id -g)"' "/out/'"$NAME"'"
  dumpe2fs -h "/out/'"$NAME"'" 2>/dev/null | grep -E "volume name|Block count|Free blocks|features"
'
echo "model volume: $OUT (${MB} MB, ext2, label $LABEL)"
