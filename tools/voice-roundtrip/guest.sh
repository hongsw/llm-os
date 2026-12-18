#!/usr/bin/env bash
# guest.sh <name> <mem-GB> <vcpus> <port> <volume|-> [kernel arguments...]
#
# Boots the unmodified image like scripts/run.sh, for a host whose memory is
# already taken by other services: guest RAM is a file in $W/ram instead of
# anonymous memory, and the container may hold at most $LIMIT (default: guest + 1 GB), so the host
# kernel can always write cold guest pages out instead of killing something.
# RAM=anon gives ordinary anonymous memory instead, to compare (speed.py).
# Needs the llmos-qemu Docker image (scripts/qemu.sh builds it).
set -euo pipefail
NAME=$1 MEM=$2 SMP=$3 PORT=$4 VOL=$5; shift 5
W=${W:-$HOME/llmos-voice}; B=${B:-$W/repo/build}; LIMIT=${LIMIT:-$((MEM + 1))g}
CMD="console=ttyS0 earlycon loglevel=error ip=dhcp"; DATA=()
if [ "$VOL" != - ]; then
  DATA=(-drive "if=none,id=d1,format=raw,file=$VOL" -device nvme,drive=d1,serial=llmos0001)
  CMD="$CMD uniapp.data=auto"
fi
mkdir -p "$W/ram"; rm -f "$W/ram/$NAME"
if [ "${RAM:-file}" = anon ]; then BACK="memory-backend-ram,id=ram,size=${MEM}G"
else BACK="memory-backend-file,id=ram,size=${MEM}G,mem-path=$W/ram/$NAME,share=on"; fi
exec docker run --rm -i --name "$NAME" --device /dev/kvm --network host --user "$(id -u):$(id -g)" \
  --group-add "$(stat -c %g /dev/kvm)" --memory "$LIMIT" --memory-swap "$LIMIT" -v "$W":"$W" llmos-qemu \
  qemu-system-x86_64 -machine q35,kernel-irqchip=split,accel=kvm,memory-backend=ram \
  -object "$BACK" \
  -cpu host,+x2apic -smp "$SMP" -m "${MEM}G" -nographic -no-reboot \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:8080" \
  -device virtio-net-pci,netdev=n0,disable-legacy=on,disable-modern=off \
  -device virtio-rng-pci,disable-legacy=on,disable-modern=off \
  "${DATA[@]}" -kernel "$B/asterinas/aster-nix-osdk-bin" -initrd "$B/initramfs.cpio.gz" \
  -append "$CMD uniapp.mode=app $*"
