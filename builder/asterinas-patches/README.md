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
| `9011-framebuffer-mirror-pause-in-graphics-mode.patch` | Stop the `9006` console copy while a VT is in graphics mode (`KDSETMODE KD_GRAPHICS`). A program that draws on the framebuffer itself, the Flutter screen ([docs/flutter-ui.md](../../docs/flutter-ui.md)), sets that mode like an X server does; without this the kernel log and the BEAM's console output were still drawn over its picture. Back in text mode the copy resumes. Built and booted on x86-64 only. |
| `9012-socket-fionread.patch` | `ioctl(FIONREAD)` (`SIOCINQ`) on Unix stream and TCP sockets: the bytes a read would return now. Upstream answers it only for pipes, ttys and inotify; on a socket it was `ENOTTY`. The Dart VM asks it before every socket read, and with the error its read loop never ended: the Flutter screen's UI thread spun at 100% after its first HTTP response and drew no more frames ([docs/flutter-ui.md](../../docs/flutter-ui.md)). Built and booted on x86-64 only. |
| `9013-ext2-fsync-syncs-filesystem.patch` | `fsync`/`fdatasync` of an ext2 file writes back the whole filesystem (every cached inode, directories included, then the bitmaps, group descriptors and superblock), as `syncfs` does. Upstream wrote only the file's data, indirect blocks and inode table; a new file's directory entry and the bitmaps stayed in the page cache until the next `sync(2)` (init calls it every 30 s), so a power cut right after saving lost `setup.json`, the API key and the newest audit line, though fsync had returned. Erlang cannot fsync a directory, so llm-os cannot work around it. `scripts/powercut-test.py`: 0 of 3 rounds kept the save before, 20 of 20 after ([docs/persistence.ko.md](../../docs/persistence.ko.md) 13절). An fsync now costs about 1 s for the first save on a fresh volume and 0.1 s after. Reported upstream as [asterinas/asterinas#4617](https://github.com/asterinas/asterinas/issues/4617) (draft: [docs/asterinas-upstream-ext2-fsync.md](../../docs/asterinas-upstream-ext2-fsync.md)). Built and booted on x86-64 only. |

## riscv64 (`scripts/build-riscv64.sh`)

The riscv64 kernel uses the same Asterinas commit and the same list above, except
`9004` (it calls the x86 IOAPIC GSI mapping and does not compile for riscv64; the
`virt` machine's devices are virtio-mmio anyway) and `9007` (QEMU's virtio-mmio ignores
register writes that are not 32 bits wide, so with the 16-bit notify virtio-net never
transmits). The other x86-specific patches only touch `arch/x86` files or devices that
`virt` does not have and are applied unchanged. See [docs/riscv.md](../../docs/riscv.md).
Patches in `riscv64/` are applied to the riscv64 kernel only:

| Patch | Why |
|---|---|
| `riscv64/9101-riscv-qemu-ramfb.patch` | Asterinas does not read a framebuffer from the device tree on RISC-V (a `TODO` up to `main` of 2026-12). With `-device ramfb` and a `-kernel` boot nothing sets one up, so the kernel does it: it finds fw_cfg's `etc/ramfb`, picks a 2 MiB block at the top of RAM, configures an 800x600 XRGB8888 scan-out by fw_cfg DMA and reports it as the boot framebuffer. Also maps `CachePolicy::WriteCombining` to Svpbmt `NC` (the framebuffer component asks for it; RISC-V panicked with "unsupported cache policy"). |
| `riscv64/9102-clone-tls-order-riscv.patch` | `clone` read its 4th and 5th arguments in x86 order (`ctid`, `tls`); RISC-V passes `tls` first, so every musl thread got a wrong thread pointer and `beam.smp` died with SIGSEGV. Same change as upstream `7cdfd3df` (2026-12-05, after v0.19.0). |
