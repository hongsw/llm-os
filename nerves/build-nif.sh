#!/usr/bin/env bash
# build-nif.sh  — run inside the llmos-nerves container (nerves/run.sh nif)
#
# Builds the same NIF as builder/Dockerfile (native/llmos_nif + llama.cpp at
# the same commit + native/llama_shim), but with the Nerves toolchain
# (x86_64-nerves-linux-musl, gcc 15) against the Nerves system's sysroot, and
# as a shared object instead of an archive linked into beam.smp: Nerves'
# beam.smp is the system's own, dynamically linked, and loads NIFs with
# dlopen. The result goes to rootfs_overlay/usr/lib/llmos_nif.so, where
# :erlang.load_nif(~c"llmos_nif", 0) in app/lib/llmos/native.ex finds it
# through the dynamic loader's default path; the app is not changed.
set -euo pipefail
W=/w; OUT=$W/nerves/llmos_fw/rootfs_overlay/usr/lib; WORK=$W/build/nerves/nif
JOBS=${JOBS:-8}; NIF_FEATURES=${NIF_FEATURES-llm llama}; NIF_TARGET_CPU=${NIF_TARGET_CPU:-x86-64-v3}
LLAMA_CPP_REF=${LLAMA_CPP_REF:-$(sed -n 's/^ARG LLAMA_CPP_REF=//p' $W/builder/Dockerfile)}
ART=${HOME}/.nerves/artifacts
SYS=$(ls -d "$ART"/nerves_system_x86_64-portable-*); TC=$(ls -d "$ART"/nerves_toolchain_x86_64_nerves_linux_musl-*)
SYSROOT=$SYS/staging; CROSS=$TC/bin/x86_64-nerves-linux-musl-
CC="${CROSS}gcc --sysroot=$SYSROOT"; CXX="${CROSS}g++ --sysroot=$SYSROOT"
"${CROSS}gcc" --version | head -1
mkdir -p "$WORK" "$OUT"

# llama.cpp: same commit and flags as builder/Dockerfile, Nerves compilers.
L=$WORK/llama.cpp
if [ ! -d "$L/.git" ]; then
  git init -q "$L" && git -C "$L" remote add origin https://github.com/ggml-org/llama.cpp
fi
if [ "$(git -C "$L" rev-parse HEAD 2>/dev/null)" != "$LLAMA_CPP_REF" ]; then
  git -C "$L" fetch -q --depth 1 origin "$LLAMA_CPP_REF" && git -C "$L" checkout -q FETCH_HEAD
fi
cmake -S "$L" -B "$WORK/llama-build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=x86_64 \
  -DCMAKE_C_COMPILER="${CROSS}gcc" -DCMAKE_CXX_COMPILER="${CROSS}g++" -DCMAKE_SYSROOT="$SYSROOT" \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_TOOLS=OFF \
  -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_OPENSSL=OFF \
  -DGGML_NATIVE=OFF -DGGML_AVX=ON -DGGML_AVX2=ON -DGGML_FMA=ON -DGGML_F16C=ON \
  -DGGML_BMI2=ON -DGGML_OPENMP=OFF -DGGML_CCACHE=OFF >"$WORK/cmake.log" 2>&1 || { tail -40 "$WORK/cmake.log"; exit 1; }
cmake --build "$WORK/llama-build" -j"$JOBS" --target llama >"$WORK/llama-build.log" 2>&1 || { tail -60 "$WORK/llama-build.log"; exit 1; }
A=$WORK/lib; mkdir -p "$A"; find "$WORK/llama-build" -name '*.a' -exec cp {} "$A/" \;
$CXX -O2 -std=c++17 -fPIC -Wall -I"$L/include" -I"$L/ggml/include" \
  -c $W/native/llama_shim/llmos_llama.cpp -o "$WORK/llmos_llama.o"
"${CROSS}ar" rcs "$A/libllmos_llama.a" "$WORK/llmos_llama.o"
ls -l "$A"

# The Rust NIF as a cdylib for the musl target, linked by the Nerves gcc
# against the system's dynamic musl (no crt-static), with the llama.cpp
# archives and libstdc++ (the system ships libstdc++.so.6).
cd $W/native/llmos_nif
export CARGO_TARGET_DIR=$WORK/target
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER="${CROSS}gcc"
export RUSTFLAGS="-C target-cpu=$NIF_TARGET_CPU -C target-feature=-crt-static -C link-self-contained=no \
 -C link-arg=--sysroot=$SYSROOT -C link-arg=-Wl,--start-group -C link-arg=$A/libllmos_llama.a \
 -C link-arg=$A/libllama.a -C link-arg=$A/libggml.a -C link-arg=$A/libggml-cpu.a -C link-arg=$A/libggml-base.a \
 -C link-arg=-Wl,--end-group -C link-arg=-lstdc++ -C link-arg=-lm"
cargo rustc --release --target x86_64-unknown-linux-musl --lib --crate-type cdylib \
  --no-default-features --features "$NIF_FEATURES" 2>&1 | grep -E "undefined reference|error|Finished" | sort | uniq -c | head -20
SO=$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/libllmos_nif.so
"${CROSS}strip" -o "$OUT/llmos_nif.so" "$SO"
file "$OUT/llmos_nif.so"
"${CROSS}readelf" -d "$OUT/llmos_nif.so" | grep NEEDED
"${CROSS}nm" -D --defined-only "$OUT/llmos_nif.so" | grep -i nif_init
ls -l "$OUT/llmos_nif.so"
