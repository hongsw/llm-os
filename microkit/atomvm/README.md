# AtomVM Microkit port probe

This target pins AtomVM `v0.6.6` commit `ff993a80963298b532c1e573f883951ecaac9fef`. The `pd/` target runs one AtomVM `GlobalContext`: its Erlang supervisor monitors a real child, receives its `intentional` DOWN after request A, then starts a distinct child for request B. The PD reads the returned eight-element AtomVM tuple and prints the actual binary request/reply terms and decoded PIDs; they are not C literals.

```sh
cmake -S microkit/atomvm -B build/atomvm-probe -DATOMVM_SOURCE_DIR=/path/to/AtomVM
cmake --build build/atomvm-probe --verbose
```

For the actual x86-64 Microkit guest (run on the linux builder):

```sh
cd microkit/atomvm/pd
make BUILD_DIR=build MICROKIT_SDK=/path/to/microkit-sdk-2.4.0 \
  ATOMVM_SOURCE_DIR=/path/to/AtomVM MICROKIT_CONFIG=debug
timeout 35s docker run --rm -v "$PWD/build:/work" llmos-qemu:latest \
  qemu-system-x86_64 -cpu qemu64,+fsgsbase,+pdpe1gb,+xsaveopt,+xsave \
  -m 1G -display none -serial mon:stdio \
  -kernel /work/sel4_32.elf -initrd /work/loader.img \
  | tee build/serial-actual-2026-12-14.log
```

The makefile validates that the supplied AtomVM checkout is exactly
`ff993a80963298b532c1e573f883951ecaac9fef` (the `v0.6.6` tag), uses its
`tools/packbeam/PackBEAM`, and requires `clang`, `x86_64-linux-gnu-ld`, and
`gperf` on `PATH`. Build PackBEAM from that checkout before invoking `make`.
`build-service-avm.sh` uses immutable linux/amd64 image digests for Gleam
1.12.0 and OTP 27; AtomVM v0.6.6 rejects OTP-28 `AtU8` atom-table BEAMs.
The current raw serial capture is committed at
`evidence/serial-actual-2026-12-14.log`; its final four `AVM|` lines show the
decoded tuple values.
