#!/usr/bin/env bash
# build-flutter-engine.sh       -> build/flutter-engine/{libflutter_engine.so, gen_snapshot}
#
# Builds the release (AOT) Flutter engine for the embedder API from source.
# Google publishes the linux-x64 embedder library only as a debug (JIT) build;
# a release one has to be built (docs/flutter-ui.md, "release AOT engine").
# scripts/build-flutter-ui.sh uses this directory when it exists: the app is
# then compiled ahead of time (app.so) and the image carries no Dart compiler.
#
# Needs an x86-64 Linux host with git, curl, python3 and ninja, about 30 GB of
# disk in WORK and an hour or so on 8 cores. The sources come from the
# flutter/flutter monorepo at the tag that matches the Flutter SDK used for
# the app (FLUTTER_TAG). The tag's bin/internal/engine.version (the engine
# hash Google's prebuilt artifacts use) is checked against FLUTTER_ENGINE.
#
#   WORK=$HOME/flutter-engine-src   checkout (kept, so a second run is quick)
#   JOBS=8                          ninja jobs
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
BUILD=${BUILD:-$ROOT/build}
WORK=${WORK:-$HOME/flutter-engine-src}
JOBS=${JOBS:-8}
FLUTTER_TAG=${FLUTTER_TAG:-3.44.0}
FLUTTER_ENGINE=${FLUTTER_ENGINE:-4c525dac5ebe5971c5708ef73558ed8edcf4a362}

mkdir -p "$WORK"; cd "$WORK"
[ -d depot_tools ] || git clone -q --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git
export PATH=$WORK/depot_tools:$PATH DEPOT_TOOLS_UPDATE=0
[ -d flutter ] || git clone -q --depth 1 --branch "$FLUTTER_TAG" https://github.com/flutter/flutter.git
cd flutter
engine=$(cat bin/internal/engine.version)
[ "$engine" = "$FLUTTER_ENGINE" ] || { echo "flutter $FLUTTER_TAG has engine $engine, expected $FLUTTER_ENGINE" >&2; exit 1; }
[ -f .gclient ] || cp engine/scripts/standard.gclient .gclient
gclient sync -D --no-history -j "$JOBS"

cd engine/src
# depot_tools' ninja and vpython3 are wrappers that need its own bootstrap;
# the host's ninja and python3 are enough for the targets used here.
mkdir -p "$WORK/shim"; ln -sf "$(command -v python3)" "$WORK/shim/vpython3"
export PATH=$WORK/shim:${PATH#"$WORK/depot_tools:"}
./flutter/tools/gn --runtime-mode release --no-rbe --no-goma --no-enable-unittests --no-prebuilt-dart-sdk
ninja -j "$JOBS" -C out/host_release flutter/shell/platform/embedder:flutter_engine gen_snapshot

out="$BUILD/flutter-engine"; rm -rf "$out"; mkdir -p "$out"
cp out/host_release/libflutter_engine.so "$out/"
strip "$out/libflutter_engine.so"
cp out/host_release/gen_snapshot "$out/gen_snapshot"
echo "$FLUTTER_ENGINE" > "$out/ENGINE"
(cd "$out" && sha256sum libflutter_engine.so gen_snapshot > SHA256SUMS)
ls -l "$out"
