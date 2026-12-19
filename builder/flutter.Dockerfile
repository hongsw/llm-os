# syntax=docker/dockerfile:1.7
# llm-os Flutter screen (docs/flutter-ui.md): /opt/flutter for the initramfs.
#
#   embedder  native/flutter_fb against libflutter_engine.so, plus the glibc
#             it needs
#   bundle    ui/flutter -> flutter_assets (fonts) and the app code
#   out       /opt/flutter/{flutter_fb, lib/, icudtl.dat, flutter_assets/, app.so}
#
# FLUTTER_MODE=release (what scripts/build-flutter-ui.sh picks when
# build/flutter-engine exists): the engine built by
# scripts/build-flutter-engine.sh, passed as the build context "engine", and
# the app compiled ahead of time with its gen_snapshot into app.so.
# FLUTTER_MODE=debug: Google's prebuilt linux-x64 embedder engine (debug/JIT,
# the only embedder build Google publishes) and kernel_blob.bin.
#
# Engine and framework must match: Flutter 3.44.0 = engine 4c525dac.

ARG FLUTTER_IMAGE=ghcr.io/cirruslabs/flutter:3.44.0
ARG FLUTTER_MODE=debug

FROM debian:bookworm-slim AS embedder
RUN apt-get update -q && apt-get install -yq --no-install-recommends gcc libc6-dev curl unzip ca-certificates >/dev/null
ARG FLUTTER_ENGINE=4c525dac5ebe5971c5708ef73558ed8edcf4a362
ARG EMBEDDER_SHA256=ca52f018dd23c6f38a51482a67d60f410dc83fa3399a5c559375e30fea952eeb
ARG ARTIFACTS_SHA256=62c031502c444acc76ceb7574b540c6aa71f495dee845f2b43f28734f95e3864
WORKDIR /engine
RUN base=https://storage.googleapis.com/flutter_infra_release/flutter/${FLUTTER_ENGINE}/linux-x64 && \
    curl -sfL -o embedder.zip $base/linux-x64-embedder.zip && \
    curl -sfL -o artifacts.zip $base/artifacts.zip && \
    echo "${EMBEDDER_SHA256}  embedder.zip" | sha256sum -c - && \
    echo "${ARTIFACTS_SHA256}  artifacts.zip" | sha256sum -c - && \
    unzip -q embedder.zip -d embedder && unzip -q artifacts.zip icudtl.dat -d . && rm -f *.zip
COPY native/flutter_fb /src
COPY --from=engine . /release
ARG FLUTTER_MODE
# The header (embedder.h) is the same for both modes; the library is not.
RUN if [ "$FLUTTER_MODE" = release ]; then \
      grep -qx "$FLUTTER_ENGINE" /release/ENGINE && \
      (cd /release && sha256sum -c SHA256SUMS) && \
      cp /release/libflutter_engine.so embedder/libflutter_engine.so; fi && \
    mkdir -p /out/opt/flutter/lib && \
    cc -O2 -Wall -Wextra -Werror -o /out/opt/flutter/flutter_fb /src/flutter_fb.c \
       -Iembedder -Lembedder -lflutter_engine -lpthread -s && \
    cp embedder/libflutter_engine.so icudtl.dat /out/opt/flutter/ && \
    mv /out/opt/flutter/libflutter_engine.so /out/opt/flutter/lib/ && \
    for l in ld-linux-x86-64.so.2 libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0; do \
      cp -L /lib/x86_64-linux-gnu/$l /out/opt/flutter/lib/; done && \
    cp embedder/LICENSE.embedder-archive.md /out/opt/flutter/ && \
    ls -l /out/opt/flutter /out/opt/flutter/lib

FROM ${FLUTTER_IMAGE} AS bundle
COPY ui/flutter /src
COPY --from=engine . /release
WORKDIR /src
ARG FLUTTER_MODE
# NanumGothic (SIL OFL 1.1), pinned by checksum.
ARG FONTS=https://raw.githubusercontent.com/google/fonts/main/ofl/nanumgothic
RUN cd fonts && \
    curl -sfLO $FONTS/NanumGothic-Regular.ttf && curl -sfLO $FONTS/NanumGothic-Bold.ttf && curl -sfLO $FONTS/OFL.txt && \
    printf '%s\n' \
      '76f45ef4a6bcff344c837c95a7dcc26e017e38b5846d5ae0cdcb5b86be2e2d31  NanumGothic-Regular.ttf' \
      'f96298f9fb18e364d2370f4c3ce948ac67a2b61af992d7234bc15c42b033c674  NanumGothic-Bold.ttf' \
      | sha256sum -c - && \
    cd .. && rm -rf build .dart_tool && flutter --version && \
    flutter pub get && flutter test && flutter build bundle --$FLUTTER_MODE && \
    cp fonts/OFL.txt build/flutter_assets/fonts/OFL-NanumGothic.txt && mkdir -p build/aot && \
    if [ "$FLUTTER_MODE" = release ]; then \
      F=$(dirname "$(dirname "$(readlink -f "$(command -v flutter)")")") && \
      $F/bin/cache/dart-sdk/bin/dartaotruntime \
        $F/bin/cache/dart-sdk/bin/snapshots/frontend_server_aot.dart.snapshot \
        --sdk-root $F/bin/cache/artifacts/engine/common/flutter_patched_sdk_product/ \
        --target=flutter --aot --tfa --no-print-incremental-dependencies \
        -Ddart.vm.product=true -Ddart.vm.profile=false \
        --packages .dart_tool/package_config.json --output-dill build/app.dill \
        package:llmos_ui/main.dart && \
      /release/gen_snapshot --deterministic --snapshot_kind=app-aot-elf \
        --elf=build/aot/app.so --strip build/app.dill; fi && \
    du -sh build/flutter_assets build/aot

FROM scratch AS out
COPY --from=embedder /out/ /
COPY --from=bundle /src/build/flutter_assets /opt/flutter/flutter_assets
COPY --from=bundle /src/build/aot/ /opt/flutter/
