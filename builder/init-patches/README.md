# /init patches

Applied in order to `upstream/elixir_unikernel/init/init.c` by `builder/Dockerfile` and
`builder/riscv64.Dockerfile` before it is compiled. The submodule itself is not changed.

| Patch | Why |
|---|---|
| `0001-boot-screen.patch` | The console is also the boot screen (800x600 framebuffer, 100 columns). Clears it and draws the `llm-os` logo before the first log line, and prints `topic: text` messages as an aligned `[init] topic    text` column. `llmos.banner=off` skips the logo and the clear. |
