# llm-os kernel patches

Applied to Asterinas after upstream's `upstream/elixir_unikernel/builder/asterinas-patches/*.patch`
(numbers from 9001 so they sort last). Same licence as Asterinas (MPL-2.0).

| Patch | Why |
|---|---|
| `9001-pin-unwinding-0.2.10.patch` | `cargo osdk` resolves dependencies afresh for its generated base crate and ignores the workspace `Cargo.lock`. `unwinding` 0.2.11 (published 2026-11-06) does not compile with the nightly Asterinas `ec5bb9e` pins (`nightly-2026-07-21`), so an unmodified upstream build fails since that date. Pinning `=0.2.10`, the version in Asterinas's own lock file, restores it. |
| `9002-framebuffer-no-panic-on-iomem.patch` | BIOS GRUB can pass the VGA text buffer as the framebuffer; skip it with a warning instead of panicking. |
| `9003-nvme-cap-msix-vectors.patch` | VirtualBox's NVMe MSI-X table is large enough to exhaust the IRQ lines; allocate at most 16 vectors. |
| `9004-virtio-pci-intx-fallback.patch` | VirtualBox's `virtio-net` has no MSI-X capability; fall back to PCI INTx and recognise the transitional device ID. |
| `9005-virtio-net-optional-config-fields.patch` | VirtualBox omits the optional `virtio-net` config fields; read them as zero. |
| `9006-framebuffer-console-mirror.patch` | Request an 800x600 framebuffer and copy kernel log and `ttyS0` output to it, so the VM display shows the boot. |
| `9007-virtio-16bit-queue-notify.patch` | Notify modern virtqueues with a 16-bit write; a 32-bit write fails at VirtualBox's notify offsets. |
| `9008-apic-periodic-timer-order.patch` | Program the APIC timer's divider and mode before the initial count. In the old order the AP's first countdown ran as a 30 µs one-shot and, under VirtualBox on Hyper-V, expired before periodic mode was set: the second CPU never got a timer interrupt and never preempted. |
| `9009-sched-spare-last-cpu.patch` | `spare_cpu=last` keeps threads off the CPU with the highest APIC ID. VirtualBox serves guest timers from that vCPU's host thread; while it spins without VM exits (ggml's barrier) every guest timer stops. |
| `9010-page-cache-readahead.patch` | A page-cache miss reads the following absent pages too, in one request (`read_pages_async`, which upstream has but does not use for reads). Without it every miss was a separate 4 KiB NVMe request. |
