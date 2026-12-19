# syntax=docker/dockerfile:1.7
# An app's Flutter screen (docs/apps/README.md), built like the home screen
# (builder/flutter.Dockerfile, stage bundle) so that it runs on the image's
# engine: same Flutter (3.44.0 = engine 4c525dac), same gen_snapshot.
#
# Build contexts: app = the Flutter project (pubspec.yaml), engine = the
# release engine directory (scripts/build-flutter-engine.sh) or an empty
# directory for FLUTTER_MODE=debug. scripts/build-app.sh runs this.
#
#   out  /flutter_assets  /app.so (release)

ARG FLUTTER_IMAGE=ghcr.io/cirruslabs/flutter:3.44.0
ARG FLUTTER_MODE=release

FROM ${FLUTTER_IMAGE} AS bundle
COPY --from=app . /src
COPY --from=engine . /release
WORKDIR /src
ARG FLUTTER_MODE
# The screen brings its own fonts. If it asks for NanumGothic (SIL OFL 1.1)
# in fonts/, fetch it with the same pins as the home screen.
ARG FONTS=https://raw.githubusercontent.com/google/fonts/main/ofl/nanumgothic
RUN if grep -q 'fonts/NanumGothic-Regular.ttf' pubspec.yaml && [ ! -f fonts/NanumGothic-Regular.ttf ]; then \
      mkdir -p fonts && cd fonts && \
      curl -sfLO $FONTS/NanumGothic-Regular.ttf && curl -sfLO $FONTS/NanumGothic-Bold.ttf && curl -sfLO $FONTS/OFL.txt && \
      printf '%s\n' \
        '76f45ef4a6bcff344c837c95a7dcc26e017e38b5846d5ae0cdcb5b86be2e2d31  NanumGothic-Regular.ttf' \
        'f96298f9fb18e364d2370f4c3ce948ac67a2b61af992d7234bc15c42b033c674  NanumGothic-Bold.ttf' \
        | sha256sum -c -; fi
RUN PKG=$(sed -n 's/^name: *//p' pubspec.yaml | head -1) && \
    rm -rf build .dart_tool && flutter --version && \
    flutter pub get && (test ! -d test || flutter test) && flutter build bundle --$FLUTTER_MODE && \
    (test ! -f fonts/OFL.txt || cp fonts/OFL.txt build/flutter_assets/fonts/OFL-NanumGothic.txt) && mkdir -p build/aot && \
    if [ "$FLUTTER_MODE" = release ]; then \
      F=$(dirname "$(dirname "$(readlink -f "$(command -v flutter)")")") && \
      $F/bin/cache/dart-sdk/bin/dartaotruntime \
        $F/bin/cache/dart-sdk/bin/snapshots/frontend_server_aot.dart.snapshot \
        --sdk-root $F/bin/cache/artifacts/engine/common/flutter_patched_sdk_product/ \
        --target=flutter --aot --tfa --no-print-incremental-dependencies \
        -Ddart.vm.product=true -Ddart.vm.profile=false \
        --packages .dart_tool/package_config.json --output-dill build/app.dill \
        package:$PKG/main.dart && \
      /release/gen_snapshot --deterministic --snapshot_kind=app-aot-elf \
        --elf=build/aot/app.so --strip build/app.dill; fi && \
    du -sh build/flutter_assets build/aot

FROM scratch AS out
COPY --from=bundle /src/build/flutter_assets /flutter_assets
COPY --from=bundle /src/build/aot/ /
