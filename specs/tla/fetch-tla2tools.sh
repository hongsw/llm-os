#!/bin/sh
# Downloads the TLA+ tools (TLC) once and checks them. The jar is not kept
# in the repository; it goes to $TLA_TOOLS_DIR (default ~/.cache/llmos/tla).
# tla2tools.jar: MIT license (Microsoft Research), https://github.com/tlaplus/tlaplus
set -eu

VERSION=v1.8.0
SHA256=b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7
URL=https://github.com/tlaplus/tlaplus/releases/download/$VERSION/tla2tools.jar

dir=${TLA_TOOLS_DIR:-$HOME/.cache/llmos/tla}
jar=$dir/tla2tools-$VERSION.jar

sum() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

if [ ! -f "$jar" ] || [ "$(sum "$jar")" != "$SHA256" ]; then
  mkdir -p "$dir"
  tmp=$(mktemp "$dir/dl.XXXXXX")
  curl -fsSL -o "$tmp" "$URL"
  got=$(sum "$tmp")
  if [ "$got" != "$SHA256" ]; then
    rm -f "$tmp"
    echo "tla2tools.jar $VERSION: sha256 $got, expected $SHA256" >&2
    exit 1
  fi
  mv "$tmp" "$jar"
fi
echo "$jar"
