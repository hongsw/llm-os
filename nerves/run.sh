#!/usr/bin/env bash
# nerves/run.sh image|nif|firmware|disk|all|shell   (docs/base-nerves.md)
#
#   image     the llmos-nerves Docker image (Elixir/OTP 29 to match the
#             Nerves system, fwup, Rust)
#   nif       nerves/build-nif.sh: llama.cpp + Rust NIF with the Nerves
#             toolchain -> nerves/llmos_fw/rootfs_overlay/usr/lib/llmos_nif.so
#   firmware  mix firmware -> nerves/llmos_fw/_build/x86_64_dev/nerves/images/llmos_fw.fw
#   disk      fwup the .fw into a raw disk -> build/nerves/disk.img, then boot
#             it once (no snapshot) so the app partition is formatted
#   all       the four above
# LLMOS_CMDLINE (default "llmos.selftest=1 llmos.memlog=500") is baked into
# the firmware; Nerves' GRUB config has no place for per-boot arguments.
# scripts/nerves-boot-test.py and nerves/virtualbox.ps1 use the API without a
# key: add llmos.api_key_auto=0 for them.
# LLMOS_KARGS (default empty) is appended to the kernel command line: the
# system's fwup.conf and grub.cfg are copied into the project with that one
# change (VirtualBox uses "isolcpus=1", docs/base-nerves.md).
# Mix, Hex and the Nerves artifacts live under .home/ in the repository.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT"
export LLMOS_CMDLINE=${LLMOS_CMDLINE-llmos.selftest=1 llmos.memlog=500}
export LLMOS_KARGS=${LLMOS_KARGS-}
c() {
  mkdir -p .home
  docker run --rm -u "$(id -u):$(id -g)" -e HOME=/w/.home -e MIX_HOME=/w/.home/.mix \
    -e HEX_HOME=/w/.home/.hex -e CARGO_HOME=/w/.home/.cargo -e MIX_TARGET=x86_64 \
    -e LLMOS_CMDLINE -e LLMOS_KARGS -e JOBS="${JOBS:-6}" -v "$ROOT":/w -w /w/nerves/llmos_fw llmos-nerves bash -c "$*"
}
image() { docker build -q -t llmos-nerves nerves; }
nif() { c /w/nerves/build-nif.sh; }
firmware() {
  c 'mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null &&
     mix archive.install --force hex nerves_bootstrap >/dev/null && mix deps.get >/dev/null &&
     S=$(ls -d $HOME/.nerves/artifacts/nerves_system_x86_64-portable-*)/images &&
     mkdir -p _build/llmos && sed "s|\${NERVES_SYSTEM}/images/grub.cfg|/w/nerves/llmos_fw/_build/llmos/grub.cfg|" $S/fwup.conf > _build/llmos/fwup.conf &&
     sed "s|console=ttyS0\$|console=ttyS0 $LLMOS_KARGS|" $S/grub.cfg > _build/llmos/grub.cfg && grep -h "^ *linux" _build/llmos/grub.cfg &&
     mix firmware 2>&1 | grep -E "warning: |error|Firmware (UUID|built)|\\*\\*" | grep -v "lib/llmos/" || true;
     ls -l _build/x86_64_dev/nerves/images/llmos_fw.fw'
}
disk() {
  mkdir -p build/nerves
  c 'fwup -a -q -i _build/x86_64_dev/nerves/images/llmos_fw.fw -t complete -d /w/build/nerves/disk.img'
  # First boot formats the application partition (/root); later boots use
  # snapshot=on and start from this state.
  LLMOS_QEMU_NAME=llmos-qemu-nerves-disk timeout 120 scripts/qemu.sh -machine q35,accel=kvm -cpu host -smp 2 -m 1G -nographic -no-reboot \
    -drive if=none,id=d0,format=raw,file=build/nerves/disk.img -device virtio-blk-pci,drive=d0 \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0 </dev/null 2>&1 | \
    grep -m1 -aE "LLMOS listening|Kernel panic" || true
  sleep 3; docker rm -f llmos-qemu-nerves-disk >/dev/null 2>&1 || true
  ls -l build/nerves/disk.img
}
case "${1:-all}" in
  image) image ;; nif) nif ;; firmware) firmware ;; disk) disk ;;
  all) image; nif; firmware; disk ;;
  shell) c bash ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
