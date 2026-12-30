# syntax=docker/dockerfile:1.7
# llm-os builder: adds a Rust NIF to elixir_unikernel's static beam.smp.
#
# The slow part (static x86-64 OTP + Elixir) is NOT repeated here. Two stages
# of the unmodified upstream Dockerfile are built first and used as bases:
#
#   llmos-otp-cross   upstream stage `otp-cross`: /src/otp (cross tree, objects
#                     still there), /opt/otp-x86 (static ERTS), /sysroot
#   llmos-elixir      upstream stage `elixir`: native OTP + Elixir, /opt/otp-x86
#
# (scripts/build.sh does that.) What this file adds:
#
#   llama      llama.cpp (pinned commit) + native/llama_shim -> static archives
#   nif        native/llmos_nif -> llmos_nif.a (Rust staticlib, musl)
#   otp-llmos  relink beam.smp with the archive in ERTS's static NIF table
#   beam       that beam.smp and the NIF's Cargo.lock, nothing else
#   release    mix release of app/ against that ERTS, plus upstream's /init (patched)
#   out        /release /init /etc/ssl/cacert.pem /ERTS_VSN /locks
#
# The image has no dlopen, so "loading a NIF" is this link step and nothing else.

ARG RUST_IMAGE=rust:1-alpine3.22
ARG OTP_CROSS_IMAGE=llmos-otp-cross
ARG ELIXIR_IMAGE=llmos-elixir

# ------------------------------------------------------------------- llama
# Same Alpine (gcc 14.2, libstdc++) as the sysroot beam.smp is linked against.
FROM alpine:3.22 AS llama
RUN apk add --no-cache build-base cmake git linux-headers
ARG LLAMA_CPP_REPO=https://github.com/ggml-org/llama.cpp
ARG LLAMA_CPP_REF=e73bdeb3436c60a96ed02f8649078298ee5deea1
WORKDIR /src/llama.cpp
RUN git init -q . && git remote add origin ${LLAMA_CPP_REPO} && \
    git fetch -q --depth 1 origin ${LLAMA_CPP_REF} && git checkout -q FETCH_HEAD
ARG JOBS=8
# No -march=native: the instruction set is fixed here (AVX2/FMA/F16C/BMI2,
# i.e. x86-64-v3, like the Rust side). Threads are plain pthreads, no OpenMP.
RUN cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
      -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
      -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_TOOLS=OFF \
      -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_BUILD_APP=OFF \
      -DLLAMA_OPENSSL=OFF \
      -DGGML_NATIVE=OFF -DGGML_AVX=ON -DGGML_AVX2=ON -DGGML_FMA=ON -DGGML_F16C=ON \
      -DGGML_BMI2=ON -DGGML_OPENMP=OFF -DGGML_CCACHE=OFF >/tmp/cmake.log 2>&1 \
      || (tail -40 /tmp/cmake.log; exit 1) && \
    cmake --build build -j${JOBS} --target llama >/tmp/build.log 2>&1 \
      || (tail -60 /tmp/build.log; exit 1) && \
    mkdir -p /out && find build -name '*.a' -exec cp {} /out/ \; && ls -l /out
COPY native/llama_shim /src/llama_shim
RUN g++ -O2 -std=c++17 -fPIC -Wall -Iinclude -Iggml/include \
      -c /src/llama_shim/llmos_llama.cpp -o /tmp/llmos_llama.o && \
    ar rcs /out/libllmos_llama.a /tmp/llmos_llama.o && ls -l /out && \
    for l in llmos_llama llama ggml ggml-cpu ggml-base; do test -s /out/lib$l.a || { echo "missing lib$l.a"; exit 1; }; done

# --------------------------------------------------------------------- nif
FROM ${RUST_IMAGE} AS nif
RUN apk add --no-cache build-base
WORKDIR /src
COPY native/llmos_nif/Cargo.toml native/llmos_nif/Cargo.loc[k] ./
COPY native/llmos_nif/src src
# "" = add/echo only (gate 2); "llm" = candle; "llama" = llama.cpp.
ARG NIF_FEATURES="llm llama"
# x86-64-v3 = AVX2 + FMA + F16C: candle's quantized kernels pick their SIMD
# path at compile time. The guest CPU must provide these (see docs/gates).
ARG NIF_TARGET_CPU=x86-64-v3
# An explicit --target keeps RUSTFLAGS off build scripts and proc macros.
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    rustc --version && \
    RUSTFLAGS="-C target-cpu=${NIF_TARGET_CPU}" \
    cargo build --release --target x86_64-unknown-linux-musl \
      --no-default-features --features "${NIF_FEATURES}" && \
    mkdir -p /out && \
    cp target/x86_64-unknown-linux-musl/release/libllmos_nif.a /out/llmos_nif.a && \
    cp Cargo.lock /out/Cargo.lock && ls -l /out

# --------------------------------------------------------------- otp-llmos
FROM ${OTP_CROSS_IMAGE} AS otp-llmos
ARG JOBS=8
COPY --from=nif /out/llmos_nif.a /nif/llmos_nif.a
COPY --from=llama /out/ /nif/llama/
WORKDIR /src/otp
# Upstream configures with --enable-static-nifs=yes, which means "asn1 and
# crypto". STATIC_NIFS on the make command line replaces that list; ERTS's
# make_driver_tab turns each archive name into an entry `<name>_nif_init` of
# erts_static_nif_tab, so driver_tab.c has to be regenerated. lld resolves
# archives in any order, so the extra libraries can ride in LDFLAGS: the
# llama.cpp archives are only pulled in when llmos_nif.a refers to them.
RUN export ERL_TOP=$PWD && T=x86_64-alpine-linux-musl && \
    NIFS="$ERL_TOP/lib/asn1/priv/lib/$T/asn1rt_nif.a $ERL_TOP/lib/crypto/priv/lib/$T/crypto.a /nif/llmos_nif.a" && \
    for a in $NIFS; do test -s "$a" || { echo "missing $a"; exit 1; }; done && \
    llvm-nm /nif/llmos_nif.a 2>/dev/null | grep -q ' T llmos_nif_nif_init$' && \
    rm -f bin/$T/beam.jit bin/$T/beam.smp && \
    find erts/emulator -name 'driver_tab.*' -delete && \
    make -j${JOBS} emulator TARGET=$T STATIC_NIFS="$NIFS" \
      LDFLAGS="-static -fuse-ld=lld -L/nif/llama -lllmos_llama -lllama -lggml -lggml-cpu -lggml-base -lstdc++" >/tmp/relink.log 2>&1 \
      || (tail -60 /tmp/relink.log; exit 1) && \
    grep -h 'nif_init' $(find erts/emulator -name driver_tab.c) && \
    llvm-nm bin/$T/beam.smp | grep ' llmos_nif_nif_init$' && \
    mkdir -p /out && cp bin/$T/beam.smp /out/beam.smp && llvm-strip /out/beam.smp && \
    file /out/beam.smp && file /out/beam.smp | grep -q 'statically linked' && \
    ! readelf -l /out/beam.smp | grep -q INTERP && ls -l /out/beam.smp

# -------------------------------------------------------------------- beam
# All that `release` takes from the stages above. scripts/build.sh beam
# exports it, and BEAM=<that directory> puts it in this stage's place, so a
# change in app/ needs neither the C++ nor the Rust build (CI does this).
FROM scratch AS beam
COPY --from=otp-llmos /out/beam.smp /beam.smp
COPY --from=nif /out/Cargo.lock /Cargo.lock

# ----------------------------------------------------------------- release
FROM ${ELIXIR_IMAGE} AS release
ENV MIX_ENV=prod LANG=C.UTF-8 UNIAPP_ERTS=/opt/otp-x86
COPY --from=beam /beam.smp /tmp/beam.smp
RUN cp /tmp/beam.smp "$(ls -d /opt/otp-x86/erts-*)/bin/beam.smp"
WORKDIR /src/app
COPY app/mix.exs app/mix.loc[k] ./
RUN mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null && \
    mix deps.get --only prod && mix deps.compile
COPY app/config config
COPY app/lib lib
COPY app/priv priv
RUN mix release --overwrite --path /out/release && \
    file /out/release/erts-*/bin/beam.smp | grep -q 'x86-64' && \
    mkdir -p /out/locks && cp mix.lock /out/locks/mix.lock
COPY --from=beam /Cargo.lock /out/locks/Cargo.lock

# /init is upstream's with builder/init-patches applied (the boot screen);
# the release name and version are ours.
COPY upstream/elixir_unikernel/init/init.c /src/init/init.c
COPY builder/init-patches /src/init-patches
RUN cd /src && for p in init-patches/*.patch; do patch -p1 < "$p"; done
RUN ERTS_VSN=$(cat /opt/otp-x86/ERTS_VSN) && REL_VSN=$(cut -d' ' -f2 /out/release/releases/start_erl.data) && \
    echo "ERTS_VSN=$ERTS_VSN REL_VSN=$REL_VSN" && test -n "$REL_VSN" && \
    clang --target=x86_64-alpine-linux-musl --sysroot=/sysroot -fuse-ld=lld \
      -O2 -Wall -static -s -DERTS_VSN="\"$ERTS_VSN\"" \
      -DRELEASE_NAME='"llmos"' -DRELEASE_VSN="\"$REL_VSN\"" -o /out/init /src/init/init.c && \
    file /out/init | grep -q 'statically linked' && echo "$ERTS_VSN" > /out/ERTS_VSN
# Starts the exec apps shut in (docs/security-layers.ko.md 3.1). It goes to
# /opt/llmos/confine in the image (scripts/build.sh).
COPY native/confine/confine.c /src/confine/confine.c
RUN clang --target=x86_64-alpine-linux-musl --sysroot=/sysroot -fuse-ld=lld \
      -O2 -Wall -Wextra -Werror -static -s -o /out/confine /src/confine/confine.c && \
    file /out/confine | grep -q 'statically linked'
RUN mkdir -p /out/etc/ssl && cp /etc/ssl/certs/ca-certificates.crt /out/etc/ssl/cacert.pem

FROM scratch AS out
COPY --from=release /out /
