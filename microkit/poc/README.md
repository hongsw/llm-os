# x86-64 Microkit COM2 IRQ proof

Build both images with Microkit SDK 2.4.0, board `x86_64_generic`, and configuration `debug`:

```
make MICROKIT_SDK=/path/to/microkit-sdk normal no-device
```

This compiles the Rust driver and C collector, then writes the normal image to `build/loader.img` and the capability-removal image to `build-no-device/loader.img`. The Rust target `x86_64-unknown-none` must be installed (for rustup: `rustup target add x86_64-unknown-none`). Copy the matching QEMU kernel ELF to `build/sel4_32.elf`; the harness shares it for both runs.

Run `run-qemu-com2.sh /work normal` inside an Ubuntu image with `qemu-system-x86` installed. It drains QEMU's COM2 output FIFO before launch (required for the pipe backend to open), injects `Z`, and requires `RUST-DRIVER|COM2 input Z received; forwarding collector` followed by `COLLECTOR|forwarded device event received` in `qemu-com2-normal.log`.

The driver alone owns the COM2 I/O-port capability (`0x2f8..0x2ff`) and IOAPIC pin 3/vector 33 capability. For the negative test, build `system-no-device.xml` into `build-no-device/loader.img`, then run `run-qemu-com2.sh /work no-device`. It uses the same `Z` injection but requires the pre-access `RUST-DRIVER|attempting COM2 setup` marker, Microkit's `invalid I/O Port ID given '0'` rejection, and no forwarded-driver or collector-success marker. Retain `build/report.txt`, `build-no-device/report.txt`, and `qemu-com2-no-device.log` as the capability-removal evidence.
