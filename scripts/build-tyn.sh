#!/usr/bin/env bash
# build-tyn.sh: the llm-os upper layers on the Tyn kernel (docs/base-tyn.md).
#
# Tyn (https://github.com/tyn-os/kernel, MIT OR Apache-2.0) is a Rust kernel
# that loads one static musl ELF (beam.smp) and serves files from a cpio archive.
# It has no /init, no block device and no exec, so this script:
#   1. clones Tyn at TYN_REF and applies builder/tyn/*.patch,
#   2. embeds our beam.smp (static NIF + llama.cpp, from build/rootfs) in the kernel,
#   3. packs the release, /etc and the model into one cpio that QEMU loads as a
#      multiboot module, plus `tyn_argv`/`tyn_env`: the beam.smp command line and
#      environment that the elixir_unikernel /init would have built.
#
# Outputs: $BUILD/tyn/tyn-kernel  $BUILD/tyn/module.cpio
# Needs: build/rootfs (scripts/build.sh release), rustup (the toolchain is pinned in
# Tyn's rust-toolchain.toml), cpio, git. Run on the x86-64 Linux build host.
# Environment: BUILD (default build), MODEL (default: first build/models/*.gguf;
# MODEL=none packs no model), CODE_MODE (embedded|interactive, default embedded:
# with interactive loading kernel start fails on Tyn, docs/base-tyn.md), TYN_REF.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
BUILD=${BUILD:-build}
TYN_REF=${TYN_REF:-8353f677de15527d6b9abd13d9f454ed3b224401}
OUT=$BUILD/tyn; SRC=$OUT/src
REL=$BUILD/rootfs/rel
[ -d "$REL" ] || { echo "missing $REL: run scripts/build.sh release" >&2; exit 1; }
ERTS=$(cd "$REL" && ls -d erts-* | head -1)
RELVSN=$(cut -d' ' -f2 "$REL/releases/start_erl.data")
MODEL=${MODEL:-$(ls "$BUILD"/models/*.gguf 2>/dev/null | head -1)}
CODE_MODE=${CODE_MODE:-embedded}

# 1. source + patches
mkdir -p "$OUT"
if [ ! -d "$SRC/.git" ]; then git clone -q https://github.com/tyn-os/kernel "$SRC"; fi
git -C "$SRC" fetch -q origin
git -C "$SRC" checkout -q -f "$TYN_REF"
git -C "$SRC" clean -qfd
for p in builder/tyn/*.patch; do git -C "$SRC" apply "$ROOT/$p"; done
echo "tyn: $TYN_REF + $(ls builder/tyn/*.patch | wc -l) patches"

# 2. kernel with our beam.smp; the embedded fallback cpio is reduced to a stub so
# the kernel image stays small and the module lands low.
cp "$REL/$ERTS/bin/beam.smp" "$SRC/src/beam.smp.elf"
stub=$(mktemp -d); echo "llm-os: the real files come from the multiboot module" > "$stub/README"
(cd "$stub" && echo README | cpio -o -H newc --quiet) > "$SRC/src/otp-rootfs.cpio"; rm -rf "$stub"
(cd "$SRC" && cargo build -q --release --target x86_64-tyn.json \
  -Zbuild-std=core,alloc,compiler_builtins -Zbuild-std-features=compiler-builtins-mem)
cp "$SRC/target/x86_64-tyn/release/tyn-kernel" "$OUT/tyn-kernel"

# 3. module cpio
ST=$OUT/stage; rm -rf "$ST"; mkdir -p "$ST/etc" "$ST/data/models"
cp -al "$BUILD/rootfs/rel" "$ST/rel" 2>/dev/null || cp -a "$BUILD/rootfs/rel" "$ST/rel"
cp -a "$BUILD/rootfs/etc/ssl" "$ST/etc/" 2>/dev/null || true
# What /init writes at boot (setup_inetrc); the cpio is read-only on Tyn.
printf '%%%% llm-os on Tyn\n{lookup, [file, dns]}.\n{host, {127,0,0,1}, ["localhost"]}.\n{edns, 0}.\n' > "$ST/etc/inetrc"
printf 'nameserver 10.0.2.3\n' > "$ST/etc/resolv.conf"
printf '127.0.0.1 localhost\n' > "$ST/etc/hosts"
if [ "$MODEL" != none ] && [ -n "$MODEL" ]; then ln "$MODEL" "$ST/data/models/" 2>/dev/null || cp "$MODEL" "$ST/data/models/"; fi
# beam.smp argv as upstream init.c builds it for uniapp.mode=app, plus -MIscs: ERTS
# reserves a 1 GiB literal super carrier at start; Tyn has no reservations (its mmap
# is a bump allocator over identity-mapped RAM), so that would take a third of the
# 1-3 GiB user range and llama.cpp's weight buffer would not fit.
cat > "$ST/tyn_argv" <<EOF
/rel/$ERTS/bin/beam.smp
-Bd
-MIscs
128
--
-root
/rel
-bindir
/rel/$ERTS/bin
-progname
erl
--
-home
/
--
-boot
/rel/releases/$RELVSN/start
-boot_var
RELEASE_LIB
/rel/lib
-mode
$CODE_MODE
-config
/rel/releases/$RELVSN/sys
-noshell
-s
elixir
start_cli
-extra
--no-halt
EOF
# The kernel appends KERNEL_CMDLINE=<multiboot command line>.
cat > "$ST/tyn_env" <<EOF
ROOTDIR=/rel
BINDIR=/rel/$ERTS/bin
EMU=beam
PROGNAME=erl
HOME=/
LANG=C.UTF-8
TERM=dumb
RELEASE_ROOT=/rel
RELEASE_NAME=llmos
RELEASE_VSN=$RELVSN
RELEASE_MODE=$CODE_MODE
RELEASE_NODE=llmos
RELEASE_SYS_CONFIG=/rel/releases/$RELVSN/sys
ERL_CRASH_DUMP=/dev/null
ERL_INETRC=/etc/inetrc
EOF
(cd "$ST" && find . -type f | sed 's|^\./||' | sort | cpio -o -H newc --quiet) > "$OUT/module.cpio"
rm -rf "$ST"
ls -l "$OUT/tyn-kernel" "$OUT/module.cpio"
