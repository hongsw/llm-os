# /init patches

Applied in order to `upstream/elixir_unikernel/init/init.c` by `builder/Dockerfile` and
`builder/riscv64.Dockerfile` before it is compiled. The submodule itself is not changed.

| Patch | Why |
|---|---|
| `0001-boot-screen.patch` | The console is also the boot screen (800x600 framebuffer, 100 columns). Clears it and draws the `llm-os` logo before the first log line, and prints `topic: text` messages as an aligned `[init] topic    text` column. `llmos.banner=off` skips the logo and the clear. |
| `0002-data-volume-sync-mount.patch` | Data volumes are mounted with `MS_SYNCHRONOUS`. On Linux, fsync of a file does not write the block and inode bitmaps. So a power cut right after saving left the file, but its inode and blocks stayed free in the bitmaps. The next boot allocated them again (`EXT4-fs error ... doubly allocated?`, then `EIO`), and the state log refused writes until reboot (linux-min, 10 of 10 rounds of `scripts/powercut-test.py`). With this flag the ext2 driver writes the bitmaps and directory entries at once. linux-min therefore uses the ext2 driver (`CONFIG_EXT2_FS`) rather than ext4's, which does not write the inode bitmap even on a synchronous mount. `LlmOs.Store` fsyncs each state file right after opening it, because the new inode itself still waits for an fsync. Asterinas accepts the flag and does nothing with it. Its ext2 fsync is fixed by kernel patch `9013` ([docs/persistence.ko.md](../../docs/persistence.ko.md) 13절). |
| `0003-no-crash-dump.patch` | A crash dump of `beam.smp` holds what its processes had in memory: keys, tokens, conversations. Upstream writes it to `/data/erl_crash.dump`; here none is written (`ERL_CRASH_DUMP=/dev/null`), and one left by an earlier version is removed at boot. The reason a VM ended is on the console either way. `llmos.crash_dump=1` writes one to `/data/llmos/erl_crash.dump`, in the directory only root opens. |
