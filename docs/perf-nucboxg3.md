# NucBoxG3 CPU / GPU throughput (Qwen2.5-0.5B-Instruct Q4_K_M)

Measured 2026-12-13 on one machine, after the two-thread fix (kernel patches `9008`, `9009`). Every figure in the result tables was measured on the same day with the same GGUF file (SHA256 in `models/SHA256SUMS`).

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
| Ollama ([v0.40.22](https://github.com/ollama/ollama/releases/tag/v0.40.22)) | **not measured** | - | - |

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

## Other tools: what is and is not measured

The comparison was narrowed while it was running: no further third-party tools were to be installed or measured. That leaves:

- **llamafile** was stopped after three of the five questions at 2 threads. The long prompt and 4 threads were not run.
- **Ollama** was not run, so there is no figure for it here and none is estimated. The files that had been fetched (`ollama.exe` and the CPU and Vulkan libraries from the official [`ollama-windows-amd64.zip`](https://github.com/ollama/ollama/releases/download/v0.40.22/ollama-windows-amd64.zip), 1,770,695,005 bytes, published SHA256 `8c07d3b7cdc20d8d5a5e129b44f2001e1bd55a06623c448ddcfa91673103f0a8` in the release's [`sha256sum.txt`](https://github.com/ollama/ollama/releases/download/v0.40.22/sha256sum.txt)) were 44 entries, 44,211,078 bytes of the zip, taken by HTTP range requests. Each entry's CRC32 matched and `ollama.exe` had a valid Authenticode signature (Ollama Inc.); the whole-zip SHA256 could not be checked from a partial download. The files were deleted.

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
