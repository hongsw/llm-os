# AtomVM Microkit port probe

This target pins AtomVM `v0.6.6` commit `ff993a80963298b532c1e573f883951ecaac9fef`.  The `pd/` target is the runnable, single-scheduler Microkit port: it embeds a Gleam-compiled AVM, loads the BEAM from memory, invokes `service:child/1` in a real AtomVM `Context`, destroys that child deliberately, and creates a fresh context for the second request.

```sh
cmake -S microkit/atomvm -B build/atomvm-probe -DATOMVM_SOURCE_DIR=$HOME/src/AtomVM
cmake --build build/atomvm-probe --verbose
```

For the actual x86-64 Microkit guest (run on the linux builder):

```sh
cd microkit/atomvm/pd
make BUILD_DIR=build MICROKIT_CONFIG=debug
docker run --rm -v "$PWD/build:/work" llmos-qemu:latest \
  qemu-system-x86_64 -cpu qemu64,+fsgsbase,+pdpe1gb,+xsaveopt,+xsave \
  -m 1G -display none -serial mon:stdio \
  -kernel /work/sel4_32.elf -initrd /work/loader.img | tee build/serial.log
```

`build-service-avm.sh` deliberately extracts the compiler from
`ghcr.io/gleam-lang/gleam:v1.12.0-erlang`, but compiles it with OTP 27:
AtomVM v0.6.6 rejects OTP-28 `AtU8` atom-table BEAMs.  The `build/` directory
is evidence only and is not committed.  The captured boot evidence is
committed under `evidence/`.
