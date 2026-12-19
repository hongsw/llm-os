# syntax=docker/dockerfile:1.7
# llm-os builder for riscv64 (QEMU `virt`, gateway mode).
#
# The x86-64 path (builder/Dockerfile on top of two stages of the upstream
# Dockerfile) is untouched. Upstream's Dockerfile hard-codes an x86-64 sysroot
# and xcomp config, so the cross OTP stage is repeated here for riscv64 with
# the same OTP tag, configure flags and static relink. Everything still runs
# natively on the x86-64 build host; only ERTS's C code is cross-compiled
# (clang --target=riscv64-alpine-linux-musl + an Alpine riscv64 sysroot).
#
# Not included: llama.cpp and candle. The NIF is built with NIF_FEATURES=""
# (add/echo only), so the image can only run as a gateway (llmos.backend=gateway).
#
#   base       Alpine x86-64 host tools + /sysroot (Alpine riscv64)
#   otp-cross  /opt/otp-rv64: OTP with a static riscv64 beam.smp (emu flavour,
#              BEAMJIT has no riscv64 backend)
#   nif        native/llmos_nif for riscv64gc-unknown-linux-musl
#   otp-llmos  beam.smp relinked with the NIF in the static NIF table
#   release    mix release of app/ against that ERTS (llmos-elixir for mix)
#   init       upstream init.c (+ builder/init-patches) for riscv64
#   out        /release /init /etc/ssl/cacert.pem /ERTS_VSN /locks

ARG ALPINE_VERSION=3.22
ARG ELIXIR_IMAGE=llmos-elixir
ARG RUST_IMAGE=rust:1-alpine3.22

FROM alpine:${ALPINE_VERSION} AS base
ARG ALPINE_VERSION
RUN apk add --no-cache \
      build-base clang lld llvm20 linux-headers perl git autoconf automake \
      openssl-dev ncurses-dev zlib-dev zstd-dev \
      ca-certificates curl file qemu-riscv64 \
    && ln -sf /usr/lib/llvm20/bin/llvm-ar /usr/local/bin/llvm-ar \
    && ln -sf /usr/lib/llvm20/bin/llvm-ranlib /usr/local/bin/llvm-ranlib \
    && ln -sf /usr/lib/llvm20/bin/llvm-strip /usr/local/bin/llvm-strip \
    && ln -sf /usr/lib/llvm20/bin/llvm-nm /usr/local/bin/llvm-nm
RUN mkdir -p /sysroot && apk --arch riscv64 --root /sysroot --initdb \
      -X https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VERSION}/main \
      -X https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VERSION}/community \
      --allow-untrusted add --no-cache \
      musl-dev gcc g++ openssl-dev openssl-libs-static zlib-dev zlib-static \
      zstd-dev zstd-static ncurses-dev ncurses-static linux-headers \
    && ls /sysroot/usr/lib/libcrypto.a /sysroot/usr/lib/libstdc++.a /sysroot/usr/lib/crt1.o

FROM base AS otp-src
ARG OTP_TAG=OTP-29.1.1
WORKDIR /src
RUN git clone --depth 1 --branch ${OTP_TAG} https://github.com/erlang/otp.git otp
WORKDIR /src/otp
# Same fix as upstream: keep libc static.
RUN sed -i 's/LIBZSTD="-Wl,-Bstatic -lzstd -Wl,-Bdynamic"/LIBZSTD="-lzstd"/' erts/configure erts/configure.ac
ENV OTP_WITHOUT="--without-javac --without-wx --without-odbc --without-debugger \
  --without-observer --without-et --without-megaco --without-jinterface \
  --without-cdv --without-dialyzer --without-diameter --without-eldap \
  --without-erl_docgen --without-ftp --without-mnesia --without-os_mon \
  --without-reltool --without-snmp --without-tftp --without-common_test \
  --without-edoc --without-ssh --without-runtime_tools --without-syntax_tools"

# Without a JIT the emulator is built as bin/$T/beam.emu and installed as
# beam.smp, so a relink has to remove beam.emu too or make keeps the old one.
FROM otp-src AS otp-cross
ARG JOBS=8
COPY builder/xcomp/erl-xcomp-riscv64-alpine-linux-musl.conf /xcomp.conf
RUN export ERL_TOP=$PWD && \
    ./otp_build configure --xcomp-conf=/xcomp.conf \
      --enable-static-nifs=yes --disable-dynamic-ssl-lib --with-ssl=/sysroot/usr \
      --enable-builtin-zlib $OTP_WITHOUT >/tmp/xconfigure.log 2>&1 || (tail -40 /tmp/xconfigure.log; exit 1) && \
    (grep -q '^crypto *:.*skip' /tmp/xconfigure.log && echo "crypto was skipped" && exit 1 || true) && \
    ./otp_build boot -a >/tmp/xboot.log 2>&1 || (tail -40 /tmp/xboot.log; exit 1) && \
    ./otp_build release -a /opt/otp-rv64 >/tmp/xrelease.log 2>&1 || (tail -20 /tmp/xrelease.log; exit 1)
RUN export ERL_TOP=$PWD && T=riscv64-alpine-linux-musl && \
    rm -f bin/$T/beam.emu bin/$T/beam.jit bin/$T/beam.smp bin/$T/erl_child_setup && \
    make -j${JOBS} emulator TARGET=$T LDFLAGS="-static -fuse-ld=lld" >/tmp/relink.log 2>&1 || (tail -30 /tmp/relink.log; exit 1) && \
    ERTS=$(ls -d /opt/otp-rv64/erts-*) && cp bin/$T/beam.smp bin/$T/erl_child_setup $ERTS/bin/ && \
    llvm-strip $ERTS/bin/beam.smp $ERTS/bin/erl_child_setup && \
    for f in $ERTS/bin/beam.smp $ERTS/bin/erl_child_setup; do \
      echo "== $f"; file "$f"; file "$f" | grep -q 'RISC-V'; file "$f" | grep -q 'statically linked'; \
      ! readelf -l "$f" | grep -q INTERP; done && \
    basename $ERTS | sed s/erts-// > /opt/otp-rv64/ERTS_VSN && cat /opt/otp-rv64/ERTS_VSN
# No qemu-user smoke run here (upstream has one for x86-64): beam.smp starts
# erl_child_setup with exec(), which needs a riscv64 binfmt handler on the
# build host. The image is tested by booting it (scripts/run-riscv64.sh).

# --------------------------------------------------------------------- nif
FROM ${RUST_IMAGE} AS nif
RUN apk add --no-cache build-base && rustup target add riscv64gc-unknown-linux-musl
WORKDIR /src
COPY native/llmos_nif/Cargo.toml native/llmos_nif/Cargo.loc[k] ./
COPY native/llmos_nif/src src
ARG NIF_FEATURES=""
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    cargo build --release --target riscv64gc-unknown-linux-musl \
      --no-default-features --features "${NIF_FEATURES}" && \
    mkdir -p /out && \
    cp target/riscv64gc-unknown-linux-musl/release/libllmos_nif.a /out/llmos_nif.a && \
    cp Cargo.lock /out/Cargo.lock && ls -l /out

# --------------------------------------------------------------- otp-llmos
FROM otp-cross AS otp-llmos
ARG JOBS=8
COPY --from=nif /out/llmos_nif.a /nif/llmos_nif.a
WORKDIR /src/otp
RUN export ERL_TOP=$PWD && T=riscv64-alpine-linux-musl && \
    NIFS="$ERL_TOP/lib/asn1/priv/lib/$T/asn1rt_nif.a $ERL_TOP/lib/crypto/priv/lib/$T/crypto.a /nif/llmos_nif.a" && \
    for a in $NIFS; do test -s "$a" || { echo "missing $a"; exit 1; }; done && \
    llvm-nm /nif/llmos_nif.a 2>/dev/null | grep -q ' T llmos_nif_nif_init$' && \
    rm -f bin/$T/beam.emu bin/$T/beam.smp && \
    find erts/emulator -name 'driver_tab.*' -delete && \
    make -j${JOBS} emulator TARGET=$T STATIC_NIFS="$NIFS" LDFLAGS="-static -fuse-ld=lld" >/tmp/relink.log 2>&1 \
      || (tail -60 /tmp/relink.log; exit 1) && \
    grep -h 'nif_init' $(find erts/emulator -name driver_tab.c) && \
    llvm-nm bin/$T/beam.smp | grep ' llmos_nif_nif_init$' && \
    mkdir -p /out && cp bin/$T/beam.smp /out/beam.smp && llvm-strip /out/beam.smp && \
    file /out/beam.smp && file /out/beam.smp | grep -q 'statically linked' && \
    ! readelf -l /out/beam.smp | grep -q INTERP && ls -l /out/beam.smp

# ----------------------------------------------------------------- release
FROM ${ELIXIR_IMAGE} AS release
ENV MIX_ENV=prod LANG=C.UTF-8 UNIAPP_ERTS=/opt/otp-rv64
COPY --from=otp-cross /opt/otp-rv64 /opt/otp-rv64
COPY --from=otp-llmos /out/beam.smp /tmp/beam.smp
RUN cp /tmp/beam.smp "$(ls -d /opt/otp-rv64/erts-*)/bin/beam.smp"
WORKDIR /src/app
COPY app/mix.exs app/mix.loc[k] ./
RUN mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null && \
    mix deps.get --only prod && mix deps.compile
COPY app/config config
COPY app/lib lib
COPY app/priv priv
RUN mix release --overwrite --path /out/release && \
    file /out/release/erts-*/bin/beam.smp | grep -q 'RISC-V' && \
    mkdir -p /out/locks && cp mix.lock /out/locks/mix.lock
RUN mkdir -p /out/etc/ssl && cp /etc/ssl/certs/ca-certificates.crt /out/etc/ssl/cacert.pem
COPY --from=nif /out/Cargo.lock /out/locks/Cargo.lock

# -------------------------------------------------------------------- init
FROM base AS init
COPY --from=release /out /out
COPY --from=otp-cross /opt/otp-rv64/ERTS_VSN /ERTS_VSN
COPY upstream/elixir_unikernel/init/init.c /src/init/init.c
COPY builder/init-patches /src/init-patches
RUN cd /src && for p in init-patches/*.patch; do patch -p1 < "$p"; done
RUN ERTS_VSN=$(cat /ERTS_VSN) && REL_VSN=$(cut -d' ' -f2 /out/release/releases/start_erl.data) && \
    echo "ERTS_VSN=$ERTS_VSN REL_VSN=$REL_VSN" && test -n "$REL_VSN" && \
    clang --target=riscv64-alpine-linux-musl --sysroot=/sysroot -fuse-ld=lld \
      -O2 -Wall -static -s -DERTS_VSN="\"$ERTS_VSN\"" \
      -DRELEASE_NAME='"llmos"' -DRELEASE_VSN="\"$REL_VSN\"" -o /out/init /src/init/init.c && \
    file /out/init && file /out/init | grep -q 'RISC-V' && file /out/init | grep -q 'statically linked' && \
    echo "$ERTS_VSN" > /out/ERTS_VSN

FROM scratch AS out
COPY --from=init /out /
