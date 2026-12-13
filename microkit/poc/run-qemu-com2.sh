#!/usr/bin/env sh
set -eu

# Run inside the Ubuntu QEMU container. QEMU's pipe backend requires FIFOs;
# regular files silently lose the injected byte before the guest can read it.
# It opens both ends during startup, so the guest-to-host FIFO must be drained
# before QEMU is launched or its open blocks and the guest never boots.
work=${1:-/work}
mode=${2:-normal}
boot_delay=${BOOT_DELAY:-3}
run_delay=${RUN_DELAY:-2}

case "$mode" in
  normal) build_dir=$work/build ;;
  no-device) build_dir=$work/build-no-device ;;
  *)
    echo "usage: $0 [work-dir] [normal|no-device]" >&2
    exit 64
    ;;
esac

for image in "$work/build/sel4_32.elf" "$build_dir/loader.img"; do
  if [ ! -f "$image" ]; then
    echo "missing QEMU image: $image" >&2
    exit 66
  fi
done

log=$work/qemu-com2-$mode.log
rm -f "$work/com2" "$work/com2.in" "$work/com2.out"
mkfifo "$work/com2.in" "$work/com2.out"

qemu_pid=
drain_pid=
cleanup() {
  if [ -n "$qemu_pid" ] && kill -0 "$qemu_pid" 2>/dev/null; then
    kill "$qemu_pid" 2>/dev/null || true
  fi
  if [ -n "$drain_pid" ] && kill -0 "$drain_pid" 2>/dev/null; then
    kill "$drain_pid" 2>/dev/null || true
  fi
  rm -f "$work/com2" "$work/com2.in" "$work/com2.out"
}
trap cleanup EXIT HUP INT TERM

cat "$work/com2.out" > /dev/null &
drain_pid=$!
qemu-system-x86_64 \
  -cpu qemu64,+fsgsbase,+pdpe1gb,+xsaveopt,+xsave -m 1G -display none \
  -serial stdio -serial pipe:"$work/com2" \
  -kernel "$work/build/sel4_32.elf" -initrd "$build_dir/loader.img" \
  > "$log" 2>&1 &
qemu_pid=$!
sleep "$boot_delay"
printf Z > "$work/com2.in" &
inject_pid=$!
sleep "$run_delay"
kill "$qemu_pid" 2>/dev/null || true
wait "$qemu_pid" || true
qemu_pid=
# If QEMU failed before opening com2.in, do not hang waiting for its writer.
kill "$inject_pid" 2>/dev/null || true
wait "$inject_pid" || true
# Do not let an inherited FIFO writer from a failed QEMU process hang teardown.
kill "$drain_pid" 2>/dev/null || true
wait "$drain_pid" || true
drain_pid=
cat "$log"

case "$mode" in
  normal)
    driver_record=$(grep -n -F "RUST-DRIVER|COM2 input Z received; forwarding collector" "$log" | sed -n '1p')
    collector_record=$(grep -n -F "COLLECTOR|forwarded device event received" "$log" | sed -n '1p')
    driver_line=${driver_record%%:*}
    collector_line=${collector_record%%:*}
    if [ "$driver_line" -ge "$collector_line" ]; then
      echo "collector notification preceded the COM2 driver record" >&2
      exit 1
    fi
    ;;
  no-device)
    grep -F "RUST-DRIVER|attempting COM2 setup" "$log"
    if grep -F -e "RUST-DRIVER|COM2 ready; IRQ capability installed" \
      -e "RUST-DRIVER|COM2 input Z received; forwarding collector" \
      -e "COLLECTOR|forwarded device event received" "$log"; then
      echo "no-device run unexpectedly obtained COM2 access" >&2
      exit 1
    fi
    ;;
esac
