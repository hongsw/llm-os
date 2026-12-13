# x86-64 Microkit COM2 IRQ proof

Build with Microkit SDK 2.4.0, board `x86_64_generic`, configuration `debug`, and run `run-qemu-com2.sh` inside an Ubuntu image with `qemu-system-x86` installed. The expected serial evidence is `RUST-DRIVER|COM2 input Z received; forwarding collector` followed by `COLLECTOR|forwarded device event received`.

The driver alone owns the COM2 I/O-port capability (`0x2f8..0x2ff`) and IOAPIC pin 3/vector 33 capability. A negative capability test must remove the `<ioport>` and `<irq>` declarations, rebuild with the same `Z` injection, and retain the Microkit failure/report diff rather than claiming the normal path passed.
