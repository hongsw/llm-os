#!/usr/bin/env bash
# build-flutter-ui.sh            -> build/flutter-ui/opt/flutter
#
# Builds the Flutter screen (docs/flutter-ui.md) in Docker on an x86-64 Linux
# host: native/flutter_fb, the prebuilt Flutter engine and its glibc, and the
# ui/flutter app bundle. scripts/build.sh copies it into the rootfs when
# UI=flutter; the image then starts it with llmos.ui=flutter on the kernel
# command line.
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD=${BUILD:-build}
rm -rf "$BUILD/flutter-ui"; mkdir -p "$BUILD"
docker buildx build --target out --output "type=local,dest=$BUILD/flutter-ui" \
  -f builder/flutter.Dockerfile .
du -sh "$BUILD/flutter-ui/opt/flutter" "$BUILD/flutter-ui/opt/flutter"/*
