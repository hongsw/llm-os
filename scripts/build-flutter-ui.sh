#!/usr/bin/env bash
# build-flutter-ui.sh            -> build/flutter-ui/opt/flutter
#
# Builds the Flutter screen (docs/flutter-ui.md) in Docker on an x86-64 Linux
# host: native/flutter_fb, the Flutter engine and its glibc, and the
# ui/flutter app. scripts/build.sh copies it into the rootfs (UI=flutter, the
# default); the image shows it whenever there is a framebuffer.
#
# With build/flutter-engine (scripts/build-flutter-engine.sh) the engine is
# that release build and the app is compiled ahead of time (app.so).
# Without it, Google's prebuilt debug (JIT) engine is used. FLUTTER_MODE=debug
# forces the latter.
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD=${BUILD:-build}
rm -rf "$BUILD/flutter-ui"; mkdir -p "$BUILD"
ENGINE_DIR="$BUILD/flutter-engine"
if [ -z "${FLUTTER_MODE:-}" ]; then
  if [ -f "$ENGINE_DIR/libflutter_engine.so" ]; then FLUTTER_MODE=release; else FLUTTER_MODE=debug; fi
fi
if [ "$FLUTTER_MODE" = debug ]; then ENGINE_DIR=$(mktemp -d); trap 'rm -rf "$ENGINE_DIR"' EXIT; fi
echo "flutter-ui: $FLUTTER_MODE"
docker buildx build --target out --output "type=local,dest=$BUILD/flutter-ui" \
  --build-arg FLUTTER_MODE="$FLUTTER_MODE" --build-context engine="$ENGINE_DIR" \
  -f builder/flutter.Dockerfile .
du -sh "$BUILD/flutter-ui/opt/flutter" "$BUILD/flutter-ui/opt/flutter"/*
