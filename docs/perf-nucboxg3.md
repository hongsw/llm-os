# NucBoxG3 CPU / GPU throughput (Qwen2.5-0.5B-Instruct Q4_K_M)

Measured 2026-12-13 on one machine, after the two-thread fix (kernel patches `9008`, `9009`). Every figure in the result tables was measured on the same day with the same GGUF file (SHA256 in `models/SHA256SUMS`).

## v0.2.0: llm-os, llama.cpp, Ollama, llamafile, cllm

Measured 2026-12-13/14 on the same machine with the released v0.2.0 kernel and initramfs. These figures are a separate session from the tables further down; compare multipliers within one session only.

### Method

- Same question set as below (five short questions with 128 output tokens, one 435-token prompt with 16), temperature 0, repeat penalty 1.0, context 4096; medians. 24 template tokens are reused from the warm-up request, and prompt speed counts only the tokens actually processed.
- Every configuration was started from cold for each run: the VM powered off, the server process killed. **Start → first response** is the host clock from `VBoxManage startvm` (VM) or process launch (host tools) until the first chat completion succeeds. The VM figure includes about 10 s of VirtualBox firmware and ISO loading before the first serial output and GRUB's 5 s menu timeout. The host tools start on a running Windows with the model file already in the file cache, so this column compares what a user waits for, not equal work.
- llm-os VM configurations have 6 runs, the host tools 3. Runs were interleaved. Round 1 of the host tools overlapped with downloads and source reading on the same machine, and `logioptionsplus_agent` used up to about one core at times. Single boots of the same VM configuration differed by up to 1.5x (v0.1.0 one thread: 9.6 to 14.8 tok/s per-boot median), so treat differences under about 20% as noise.
- The same GGUF file for every tool (SHA256 in `models/SHA256SUMS`). Ollama imported it with `FROM <file>` and used the GGUF's chat template; prompt token counts matched llm-os.

| Tool | Version and source | Check | Notes |
|---|---|---|---|
| llm-os | [v0.2.0](https://github.com/hongsw/llm-os/releases/tag/v0.2.0), llama.cpp `e73bdeb3`; v0.1.0 kernel for the baseline | built from this repository | VirtualBox 7.2.22 under Hyper-V, 3 GiB, `spare_cpu=last` in v0.2.0 |
| llama.cpp | official [`b13171`](https://github.com/ggml-org/llama.cpp/releases/tag/b13171) Windows CPU and Vulkan zips | SHA256 matches the release digests | `llama-server -c 4096 -b 512 -ub 512 -np 1 -t N -tb N` (Vulkan: `-t 4 -ngl 99`) |
| Ollama | [v0.40.22](https://github.com/ollama/ollama/releases/tag/v0.40.22), no installer, no admin rights | every `.exe`/`.dll` used has a valid Authenticode signature (Ollama Inc. or Microsoft) | CPU and Vulkan files (58 MB fetched) taken from the 1.77 GB official zip by HTTP range requests, so the whole-zip SHA256 was not checked. Default settings run on the CPU with 4 threads (the integrated GPU is skipped); Vulkan needs `OLLAMA_IGPU_ENABLE=1` |
| llamafile | [0.10.7](https://github.com/mozilla-ai/llamafile/releases/tag/0.10.7) | SHA256 `fc6c53ebb362257d3a87df0c20e424381b16bf0d790e4e25aa64e32adfe3e9a5` matches the release digest | `--server --gpu disable`; needs a console window (with `CREATE_NO_WINDOW` it stalled while loading) |
| cllm | [local-llm-net/cllm](https://github.com/local-llm-net/cllm) `6d3f72f` | source build (gcc 12.2, `-m32`) | VirtualBox VM, 1 vCPU, 512 MB, `82540EM` NIC, GRUB multiboot ISO |

### Throughput

Baseline (1.00x) is the llm-os VM with one thread (v0.1.0). Higher multipliers are faster.

| Configuration | Generation tok/s | vs VM 1 thread | vs VM 2 threads | Prompt tok/s (435 tok) | vs VM 1 thread | vs VM 2 threads |
|---|---:|---:|---:|---:|---:|---:|
| **llm-os VM 1 thread (v0.1.0)** | 11.4 | 1.00x | 0.82x | 24.7 | 1.00x | 0.70x |
| llm-os VM 1 thread (v0.2.0) | 9.1 | 0.80x | 0.65x | 19.3 | 0.78x | 0.55x |
| **llm-os VM 2 threads (v0.2.0, default)** | 13.9 | 1.22x | 1.00x | 35.2 | 1.43x | 1.00x |
| llama.cpp CPU, 1 thread | 11.9 | 1.05x | 0.86x | 28.0 | 1.13x | 0.80x |
| llama.cpp CPU, 2 threads | 19.3 | 1.69x | 1.39x | 50.6 | 2.05x | 1.44x |
| llama.cpp CPU, 4 threads | 21.8 | 1.91x | 1.56x | 77.1 | 3.12x | 2.19x |
| llama.cpp Vulkan (iGPU) | 16.1 | 1.41x | 1.15x | 231.5 | 9.37x | 6.57x |
| Ollama CPU, 1 thread | 11.9 | 1.05x | 0.86x | 27.1 | 1.10x | 0.77x |
| Ollama CPU, 2 threads | 19.1 | 1.67x | 1.37x | 48.8 | 1.98x | 1.39x |
| Ollama default (CPU, 4 threads) | 22.5 | 1.97x | 1.61x | 84.5 | 3.42x | 2.40x |
| Ollama Vulkan (iGPU) | 16.7 | 1.46x | 1.20x | 203.0 | 8.21x | 5.76x |
| llamafile CPU, 2 threads | 16.5 | 1.45x | 1.19x | 43.2 | 1.75x | 1.22x |
| llamafile CPU, 4 threads | 16.2 | 1.42x | 1.16x | 63.7 | 2.58x | 1.81x |
| cllm | - | - | - | - | - | - |

### First-token time and start-up

Lower time is better; a higher multiplier is faster.

| Configuration | First token, short (ms) | vs VM 1 thread | First token, 435 tok (ms) | vs VM 1 thread | Start → first response (s) | vs VM 1 thread |
|---|---:|---:|---:|---:|---:|---:|
| **llm-os VM 1 thread (v0.1.0)** | 1581 | 1.00x | 20709 | 1.00x | 99.7 | 1.00x |
| llm-os VM 1 thread (v0.2.0) | 1694 | 0.93x | 25479 | 0.81x | 40.6 | 2.46x |
| **llm-os VM 2 threads (v0.2.0)** | 1036 | 1.53x | 14616 | 1.42x | 38.4 | 2.60x |
| llama.cpp CPU, 1 thread | 1138 | 1.39x | 15524 | 1.33x | 2.4 | 41x |
| llama.cpp CPU, 2 threads | 604 | 2.62x | 8607 | 2.41x | 1.7 | 60x |
| llama.cpp CPU, 4 threads | 403 | 3.92x | 5651 | 3.66x | 1.5 | 69x |
| llama.cpp Vulkan | 272 | 5.81x | 1887 | 10.97x | 2.0 | 50x |
| Ollama CPU, 1 thread | 1129 | 1.40x | 16074 | 1.29x | 4.1 | 25x |
| Ollama CPU, 2 threads | 639 | 2.47x | 8932 | 2.32x | 3.5 | 29x |
| Ollama default | 442 | 3.58x | 5201 | 3.98x | 3.2 | 31x |
| Ollama Vulkan | 283 | 5.59x | 2167 | 9.56x | 4.7 | 21x |
| llamafile CPU, 2 threads | 666 | 2.37x | 10085 | 2.05x | 1.9 | 53x |
| llamafile CPU, 4 threads | 513 | 3.08x | 6839 | 3.03x | 1.5 | 65x |
| cllm | - | - | - | - | no chat response (`/health` after 22.0) | - |

### Size

| Tool | What has to be on disk (model file, 469 MiB, not included) |
|---|---|
| llm-os v0.2.0 | boot ISO 27.0 MB (kernel 6.1 MB, initramfs 15.9 MB) |
| llama.cpp `b13171` CPU | 25.7 MB zip, 67.5 MB unpacked (all tools), on an existing OS |
| Ollama v0.40.22 | 133 MB for the CPU and Vulkan files used; the official zip is 1.77 GB, on an existing OS |
| llamafile 0.10.7 | one 367 MB executable, on an existing OS |
| cllm | 56,820-byte kernel (5.1 MB GRUB ISO) |

Host memory use: llama-server 578 MB (CPU) and 752 MB (Vulkan); Ollama 617 MB plus 42 MB for `ollama serve`, 1,036 MB with Vulkan.

### cllm: where it stops

- `make` on unmodified `main` fails: `src/network/e1000.c:113: error: 'ETH_ADDR_LEN' undeclared`. It builds after adding the one line its README gives (`#include "net.h"` after `#include "e1000.h"`). All results here are from that build.
- In VirtualBox the kernel boots and `GET /health` returns `{"status": "ok"}` after 22.0 s (median; includes firmware and GRUB's 5 s), in 9 of 10 counted boots; one boot did not answer within 60 s. One further manual boot did not answer for over 3 minutes.
- No chat completion succeeded: `POST /v1/chat/completions` returned HTTP 400 twice and timed out (3 s) the other times.
- There is no model to measure. The [README](https://github.com/local-llm-net/cllm#current-status) says llama.cpp is not linked into the kernel yet and the inference endpoints are skeletons; `src/llm.c` has placeholder tokenizer and sampler. So no substitute model was tried and no speed is given.

### Reading

- **Against the host tools at 2 threads**, the VM reaches 72% of llama.cpp's and 73% of Ollama's generation speed, and about 70% of their prompt speed. llama.cpp builds differ between guest and host, so this is not pure hypervisor cost.
- **llm-os start-up is 2.6x faster than v0.1.0** (99.7 → 38.4 s), from the readahead patch. It is still far behind starting a process on an already running OS.
- The one-thread row above is not a matched VM comparison: v0.1.0 used 2 vCPUs, while v0.2.0 used 3 (2 worker vCPUs plus the timer spare). The 3-vCPU slowdown and its timer cause were confirmed in the follow-up below.
- **The 2-thread gain over v0.1.0 was 1.22x in this session** (1.36x in the earlier one).

### Follow-up: one-thread VM timer overhead

Measured 2026-12-14 on the same N100, model file, five prompts, 128 output tokens, and warm-up as the table above. Each rate is the median of the five prompt speeds measured from the first to last streamed token with the host's monotonic clock. The sequence was crossed as v0.1.0, v0.2.0, v0.2.0, v0.1.0; v0.2.0 used the released kernel and `spare_cpu=last`.

| 3-vCPU one-thread configuration | Host tok/s, per boot | Median |
|---|---:|---:|
| v0.1.0 | 10.90, 10.81 | 10.86 |
| v0.2.0 | 8.20, 8.83 | 8.52 |
| v0.2.0 with patch `9008` omitted | 10.94, 10.90 | 10.92 |

The difference repeats at 3 vCPUs: v0.2.0 is 21.6% below v0.1.0 by host timing. The `no9008` control removes only the APIC timer-order fix from the current kernel and returns to the v0.1.0 rate. VirtualBox's per-vCPU statistics show why: with `9008`, all three vCPUs incur about 2,000 NEM exits/s even while idle and spend 3.4–3.9% of idle time executing; without it, the idle secondary CPU spends essentially 0% executing and sees 14–16 exits/s while idle (about 69/s under load). The active inference vCPU remains at about 81–86% execution with `9008` and 97% without it. This is the cost of enabling periodic APIC ticks on idle application processors under VirtualBox/NEM; removing `9008` is unsafe for two-thread inference because the second worker then loses its timer.

The original 11.4 versus 9.1 tok/s comparison also changed the VM size from 2 vCPUs (v0.1.0) to 3 (v0.2.0). In a matched 2-vCPU comparison, the three-boot host medians were 8.98 tok/s for v0.1.0 and 8.60 for v0.2.0, a 4.2% difference. The launcher now defaults the guest to `-Threads` worker vCPUs plus the spare, so a one-thread VM uses 2 vCPUs total while the two-thread default remains 3. An explicit `-Cpus` still overrides that choice.

## Hardware

| | |
|---|---|
| CPU | Intel N100, 4 cores / 4 threads, 0.8 GHz base, 3.4 GHz turbo; 2.5–2.9 GHz average while benchmarking; AVX2, FMA, F16C (no AVX-512); 6 MB L3 |
| RAM | 16 GB, one module, 3200 MT/s |
| GPU | Intel UHD Graphics (integrated, `8086:46D1`), driver 32.0.101.7088; no dedicated VRAM, Vulkan reports 8061 MiB of shared memory |
| Acceleration APIs | Vulkan 1.4 (used here; fp16, integer dot product). `OpenCL.dll` and `DirectML.dll` are present but not tested (llama.cpp has no DirectML backend). No CUDA. SYCL/OpenVINO builds were not tested. |

## Method

- Five short questions, 128 output tokens each, temperature 0, repeat penalty 1.0; medians. One 435-token prompt (16 output tokens) for prompt-processing speed. 24 tokens of the chat template are reused from the warm-up request.
- Tokens per second are the server's own figures, except the "host clock" column, which is timed by the client between the first and last streamed token. First-token time is measured at the client.
- VM configurations were booted more than once where noted; the medians pool all runs. The VM was powered off during host runs.
- A background process (`logioptionsplus_agent`) used about half of one core throughout.

## Tools

| Tool | Version | Backend | Threads and settings |
|---|---|---|---|
| llm-os VM | this repository, llama.cpp `e73bdeb3` | CPU, VirtualBox 7.2.22 under Hyper-V, 3 GiB | `llmos.threads` 1, 2 or 4; guest vCPUs as listed, plus one idle vCPU (`spare_cpu=last`) |
| llm-os VM, v0.1.0 kernel | patches up to `9007` | same | 1 thread, 2 vCPUs |
| llama.cpp ([releases](https://github.com/ggml-org/llama.cpp/releases)) | official `b13171` Windows zips, 52 commits older than the guest's, built with different flags | CPU; Vulkan | `-t N -tb N` (Vulkan: `-t 4 -ngl 99`), `-c 4096 -b 512 -ub 512 -np 1` |
| llamafile ([0.10.7](https://github.com/Mozilla-Ocho/llamafile/releases/tag/0.10.7)) | 0.10.7, SHA256 `fc6c53ebb362257d3a87df0c20e424381b16bf0d790e4e25aa64e32adfe3e9a5` (matches the release digest) | CPU (`--gpu disable`) | `-t 2 -tb 2`, other flags as llama.cpp |
| Ollama ([v0.40.22](https://github.com/ollama/ollama/releases/tag/v0.40.22)) | not measured in this session; see [v0.2.0](#v020-llm-os-llamacpp-ollama-llamafile-cllm) | - | - |

## Results

Baseline (1.00x) is the llm-os VM with one thread: the v0.1.0 kernel, re-measured on the day of the comparison. Higher multipliers are faster.

### Throughput

| Configuration | Runs | Generation tok/s | vs VM 1 thread | vs VM 2 threads | Host clock tok/s | Prompt tok/s (435 tok) | vs VM 1 thread | vs VM 2 threads |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **VM 1 thread (v0.1.0, 2 vCPU)** | 2 | 11.5 | 1.00x | 0.73x | 10.5 | 23.8 | 1.00x | 0.60x |
| VM 1 thread (fixed, 2+1 vCPU) | 1 | 10.3 | 0.89x | 0.66x | 9.9 | 21.7 | 0.91x | 0.54x |
| **VM 2 threads (fixed, 2+1 vCPU, default)** | 3 | 15.7 | 1.36x | 1.00x | 14.5 | 40.0 | 1.68x | 1.00x |
| VM 2 threads (fixed, 4+1 vCPU) | 2 | 13.2 | 1.15x | 0.84x | 12.1 | 34.0 | 1.43x | 0.85x |
| VM 4 threads (fixed, 4+1 vCPU) | 2 | 10.4 | 0.91x | 0.67x | 9.5 | 45.6 | 1.91x | 1.14x |
| llama.cpp CPU, 1 thread | 1 | 13.9 | 1.21x | 0.89x | 14.0 | 30.4 | 1.27x | 0.76x |
| llama.cpp CPU, 2 threads | 1 | 21.3 | 1.86x | 1.36x | 21.5 | 57.3 | 2.40x | 1.43x |
| llama.cpp CPU, 4 threads | 1 | 27.2 | 2.37x | 1.74x | 27.4 | 91.3 | 3.83x | 2.28x |
| llama.cpp Vulkan (iGPU) | 1 | 21.0 | 1.82x | 1.34x | 21.1 | 293.3 | 12.31x | 7.34x |
| llamafile CPU, 2 threads (partial: 3 of 5 questions) | 1 | 19.8 | 1.72x | 1.26x | 20.0 | - | - | - |

### First-token time (lower ms, higher multiplier is faster)

| Configuration | Short question ms | vs VM 1 thread | vs VM 2 threads | 435-token prompt ms | vs VM 1 thread | vs VM 2 threads |
|---|---:|---:|---:|---:|---:|---:|
| **VM 1 thread (v0.1.0)** | 1540 | 1.00x | 0.56x | 19984 | 1.00x | 0.59x |
| VM 1 thread (fixed) | 1465 | 1.05x | 0.59x | 20988 | 0.95x | 0.56x |
| **VM 2 threads (default)** | 869 | 1.77x | 1.00x | 11807 | 1.69x | 1.00x |
| VM 2 threads, 4+1 vCPU | 1000 | 1.54x | 0.87x | 14033 | 1.42x | 0.84x |
| VM 4 threads | 1081 | 1.42x | 0.80x | 10719 | 1.86x | 1.10x |
| llama.cpp CPU, 1 thread | 941 | 1.64x | 0.92x | 14329 | 1.39x | 0.82x |
| llama.cpp CPU, 2 threads | 503 | 3.06x | 1.73x | 7604 | 2.63x | 1.55x |
| llama.cpp CPU, 4 threads | 376 | 4.09x | 2.31x | 4771 | 4.19x | 2.47x |
| llama.cpp Vulkan | 210 | 7.33x | 4.14x | 1491 | 13.40x | 7.92x |
| llamafile CPU, 2 threads (partial) | 626 | 2.46x | 1.39x | - | - | - |

## Other tools in the earlier session

In the session behind the tables above, llamafile was stopped after three of five questions and Ollama was not run. Both are measured in [the v0.2.0 section](#v020-llm-os-llamacpp-ollama-llamafile-cllm).

## Model load time

The 469 MiB GGUF on the guest's ext2/NVMe volume, same machine, 2 threads, cold VM for every run. "Load" is the engine's `load_ms`; "model ready" is guest uptime when it finished (it excludes GRUB and firmware). The throughput tables above were measured before this change.

| Kernel | `llmos.load` | Runs | Load, median (range) | Model ready, median |
|---|---|---:|---:|---:|
| patches up to `9009` | `mmap` (default) | 5 | 66.1 s (58.5–67.7) | 70.6 s |
| patches up to `9009` | `read` | 1 | 93.9 s | 98.1 s |
| patches up to `9009` | `direct` | 1 | 70.5 s | 74.4 s |
| with `9010` readahead | `mmap` (default) | 5 | **11.1 s** (10.3–11.8) | **15.3 s** |
| with `9010` readahead | `read` | 1 | 17.2 s | 21.3 s |

**Cause.** An Asterinas page-cache miss read one 4 KiB page and waited for it; there was no readahead, so loading the file through `mmap` took about 120,000 NVMe requests, each a round trip through the VirtualBox device model. Upstream already has a batched page read (`read_pages_async`) but did not use it for reads. Patch `9010` makes a miss read up to 32 pages (128 KiB) in one request.

**Also tried.**

- Larger readahead windows gave no further gain: 128 pages loaded in 12.2 and 13.1 s, 512 pages in 11.8 and 13.4 s.
- Preallocating guest RAM (`VBoxInternal/PGM/RamPreAlloc`): 61.6 s with the old kernel, inside its normal range.
- `llmos.load=read` or `direct` without the kernel change: slower than `mmap`.

The launcher's `-ExtraCmdline` option passes settings such as `llmos.load=read` or `llmos.probe=read` to the guest.

**Check.** With the same request at temperature 0, the kernels with and without `9010` returned identical text.

## Memory

| Configuration | Memory |
|---|---|
| VM (measured at v0.1.0) | `beam.smp` RSS 620 MB inside the guest; the host's VirtualBox process holds 3.2 GB private (the whole guest) |
| llama.cpp CPU | 578 MB working set |
| llama.cpp Vulkan | 752 MB working set |

## Reading

- **Two threads in the VM now work:** 1.36x the generation speed, 1.68x the prompt speed and 0.6x the first-token time of the v0.1.0 configuration. Model load takes about 65 s with 1 or 2 threads.
- **More threads or vCPUs do not help here:** 4 threads need 5 vCPUs on a 4-core host, and generation drops below one thread. Two threads on 5 vCPUs are also slower than on 3. The default stays 2 threads on 2+1 vCPUs.
- **The fix costs about 10% at one thread** (10.3 against 11.5 tok/s, one run against two).
- **The VM is still well behind the host:** at 2 threads it reaches 74% of native llama.cpp's generation speed and 70% of its prompt speed. The two llama.cpp builds differ, so this is not pure hypervisor cost.
- **GPU gain:** Vulkan processes the long prompt 3.2x faster than the 4-thread CPU, but generates more slowly (21 against 27 tok/s).
- **Run-to-run spread:** an earlier session measured the v0.1.0 one-thread VM at 13.0 tok/s; the same configuration gave 11.5 on the day of this comparison. Treat differences of 10–15% as noise.
