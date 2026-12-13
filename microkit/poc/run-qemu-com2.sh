#!/usr/bin/env sh
set -eu

# Run inside the Ubuntu QEMU container.  QEMU's pipe backend requires FIFOs;
# regular files silently lose the injected byte before the guest can read it.
work=${1:-/work}
rm -f "$work/com2" "$work/com2.in" "$work/com2.out"
mkfifo "$work/com2.in" "$work/com2.out"
qemu-system-x86_64 \
  -cpu qemu64,+fsgsbase,+pdpe1gb,+xsaveopt,+xsave -m 1G -display none \
  -serial stdio -serial pipe:"$work/com2" \
  -kernel "$work/build/sel4_32.elf" -initrd "$work/build/loader.img" &
qemu_pid=$!
sleep 3
printf Z > "$work/com2.in" &
sleep 2
kill "$qemu_pid"
wait "$qemu_pid" || true
