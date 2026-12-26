# Asterinas upstream contribution and validation notes

This note separates a public upstream contribution from a local validation
experiment. It records only reproducible, public-facing facts; it does not
change the Asterinas upstream project.

## Public upstream contribution: #4487

[Asterinas PR #4487: Enforce `PATH_MAX` in `make_abs_path`](https://github.com/asterinas/asterinas/pull/4487)
is a submitted upstream contribution. It enforces the pathname boundary in
`make_abs_path` and adds a `getcwd` boundary regression test. At the time this
note was written, the PR was open for review and its GitHub check-run summary
reported 59 completed, successful checks.

## Public upstream issue: #4617 (ext2/ext4 fsync)

[Asterinas issue #4617: ext2/ext4: `fsync` of a newly created file does not persist its parent directory entry](https://github.com/asterinas/asterinas/issues/4617)
was opened on 2026-12-25 from the draft in
[asterinas-upstream-ext2-fsync.md](asterinas-upstream-ext2-fsync.md). It is an issue, not a pull
request, because the llm-os patch `9013` does not apply to upstream `main` (`2a18de4`). On `main`,
ext2 has moved to `fs_impls/ext4`, and `fsync` already writes the allocation bitmaps
(`sync_allocation_metadata`). The issue therefore asks only about the part that is still missing on
`main`: the parent directory entry of a newly created file. The `main` part comes from reading the
code and was not run. The issue includes the reproduction, the patch tested against `ec5bb9ed`, and
an untested sketch for `main`.

## Separate RISC-V FPU validation experiment

The RISC-V FPU work described here is an unsubmitted independent experiment;
it is not a change submitted by this repository to Asterinas. It is related to
[Asterinas PR #3493: Add RISC-V FPU regression test](https://github.com/asterinas/asterinas/pull/3493),
but should not be attributed to that public PR or treated as an upstream
result.

The Asterinas RISC-V guest test exercised three boundaries using D-extension
FP registers and `fcsr`:

1. A raw `ecall` syscall preserves the interrupted FP state.
2. Signal delivery starts the handler with reset FP state, and `rt_sigreturn`
   restores the interrupted state.
3. A fork-like `clone` child inherits the FP state while the parent's state is
   preserved.

All three checks passed in the Asterinas guest. The broader RISC-V regression
run still ended with four netlink assertion failures. Running the same
regression suite from an unmodified upstream baseline reproduced those same
four failures, so they are not evidence against the separate FPU experiment.

## Linux comparison scope

An isolated RISC-V Linux comparison was run through `qemu-riscv64-static`
user-mode emulation. It preserved FP state across the syscall and clone cases
and restored the interrupted state after the signal handler returned. Unlike
the Asterinas guest result, the handler did not begin with reset FP state.

This is a useful behavioral contrast, not a native RISC-V Linux-kernel
verification: qemu-user translates guest syscalls and signal delivery through
the host Linux process. A real RISC-V Linux guest/kernel FPU-context run has
not been completed, so no equivalence claim is made.

## Reproduction outline

Build and run the Asterinas guest regression suite with the project's pinned
development image:

```sh
docker run --rm --privileged --network=host -v /dev:/dev \
  -v "$PWD:/root/asterinas" -w /root/asterinas \
  asterinas/kernel-dev:0.19.0-20261012 \
  bash -lc 'make run_kernel TARGET_ARCH=riscv64 AUTO_TEST=regression'
```

Compare any FPU result with an unmodified upstream checkout as well as the
experiment checkout, and keep the Linux qemu-user result labeled as
user-mode-only evidence.

## Memory: page cache, O_DIRECT, /proc

These are local observations from llm-os (see
[asterinas-memory.md](asterinas-memory.md) for the full measurements, in
Korean). Nothing here has been reported upstream. Kernel: Asterinas
`ec5bb9e` (2026-10-10) with the llm-os patches for the `unwinding` pin, x86-64,
KVM, ext2 data volume on NVMe. Linux comparison: the 6.1 reference kernel,
same initramfs, same volume on virtio-blk.

### 1. Clean page-cache pages are never reclaimed

`/proc/meminfo` reports `MemAvailable` equal to `MemFree`, and the source says
why (`kernel/core/src/fs/fs_impls/procfs/meminfo.rs`: "Currently, no pages can
be evicted when memory is allocated"). `PageCache::evict_range` is dead code
outside ktest, and `fadvise64(POSIX_FADV_DONTNEED)` is accepted and ignored.
A file that has been read once therefore keeps its pages until it is closed
and dropped, even under memory pressure.

Reproduction: on a guest with less memory than file size + working set, read
a file with buffered `read()` (or `mmap` it and touch every page once), then
allocate anonymous memory. Linux evicts the clean file pages; Asterinas runs
out of frames. In llm-os with a 3B GGUF (1.93 GB, 2 vCPU): loaded with
buffered reads, Asterinas dies at 4 GB while Linux finishes at 4 GB with
2.37 GB not reclaimable; loaded with `mmap` (llama.cpp copies 1.27 GiB of it
into a repacked buffer and never touches those file pages again), Asterinas
needs 3712 MB and Linux runs at full speed from 2560 MB.

### 2. Out of memory is a SIGSEGV or a hang, not an OOM kill

When a user page fault cannot get a frame, `handle_page_fault` fails and
`kernel/core/src/thread/exception.rs` turns it into a fault signal: the
process dies with SIGSEGV. When a kernel heap allocation fails first, the
console shows `Failed to allocate a large slot` / `Heap allocation error,
layout = Layout { size: 0xd00, align: 8 }` and the guest stops making
progress, without a panic message. Both were seen with the same 3B model:
the heap error with `mmap` at 3584 MB, SIGSEGV with buffered reads at 4096 MB
and with the reduced configurations at 2048–2304 MB. Linux kills the process
with SIGKILL from the OOM killer, or keeps it alive by evicting file pages.

### 3. ext2 O_DIRECT read at end of file returns EINVAL

`Ext2Inode::read_direct_at` (`kernel/core/src/fs/fs_impls/ext2/inode/file.rs`)
checks that the requested length is block-aligned before it clamps the read
to the file size. llama.cpp's direct-I/O loader reads 4096-aligned chunks; for
a file whose size is not a multiple of 4096 the read that reaches end of file
fails with EINVAL on Asterinas, and llama.cpp falls back to buffered reads
(`falling back to buffered I/O due to Invalid argument`). On Linux the same
binary and the same files do not fall back. Padding the file to a multiple of
4096 removes the error on Asterinas. Which exact call fails (the short read at
end of file followed by an unaligned remainder) is inferred from the code and
the llama.cpp loop, not traced.

Reproduction: open an ext2 file of size `4096*n + r` (0 < r < 4096) with
`O_DIRECT`, `lseek` to `4096*n`, `read` 4096 bytes into an aligned buffer
(returns `r` on both kernels, expected), then `read` `4096 - r` more bytes.
Linux returns 0 at end of file; Asterinas is expected to return EINVAL (not
run in isolation).

### 4. `/proc/<pid>/status` units

`VmSize` is printed in bytes with a `kB` label
(`get_mappings_total_size()` is not divided by 1024 in
`kernel/core/src/fs/fs_impls/procfs/pid/task/status.rs`), and `VmHWM` is
missing. Seen as `VmSize=5189844992` next to `VmRSS=3457496` for the same
process.
