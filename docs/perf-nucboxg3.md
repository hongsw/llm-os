# NucBoxG3 CPU / GPU throughput (Qwen2.5-0.5B-Instruct Q4_K_M)

Measured 2026-12-13. One run per configuration on one machine.

## Hardware

| | |
|---|---|
| CPU | Intel N100, 4 cores / 4 threads, 0.8 GHz base, 3.4 GHz turbo; 2.5–2.9 GHz average while benchmarking; AVX2, FMA, F16C (no AVX-512); 6 MB L3 |
| RAM | 16 GB, one module, 3200 MT/s |
| GPU | Intel UHD Graphics (integrated, `8086:46D1`), driver 32.0.101.7088; no dedicated VRAM, Vulkan reports 8061 MiB of shared memory |
| Acceleration APIs | Vulkan 1.4 (used here; fp16, integer dot product). `OpenCL.dll` and `DirectML.dll` are present but not tested (llama.cpp has no DirectML backend). No CUDA. SYCL/OpenVINO builds were not tested. |

## Method

- Five short questions, 128 output tokens each, temperature 0; medians. One 435-token prompt for prompt-processing speed.
- VM: VirtualBox 7.2 under Hyper-V, 2 vCPUs, 3 GiB, **1 inference thread**, llm-os' llama.cpp `e73bdeb3`. With `llmos.threads=2` the model never finished loading (over 5 minutes) and HTTP stopped answering, so there is no 2-thread VM figure.
- Host: official llama.cpp `b13171` Windows builds (CPU and Vulkan, portable zip), 52 commits older than the guest's, built with different flags. VM powered off during host runs.
- First-token time is measured at the client.

## Results (baseline VM = 1.00x; higher is faster)

| Configuration | Generation tok/s | × | Prompt tok/s (435 tok) | × | First token ms (short) | × | First token ms (435 tok) | × |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| VM 2 vCPU, 1 thread | 13.0 | 1.00x | 26.9 | 1.00x | 1325 | 1.00x | 19055 | 1.00x |
| Host CPU, 1 thread | 13.6 | 1.04x | 30.3 | 1.13x | 943 | 1.41x | 14362 | 1.33x |
| Host CPU, 2 threads | 22.4 | 1.72x | 56.4 | 2.09x | 562 | 2.36x | 7726 | 2.47x |
| Host CPU, 4 threads (all) | 27.8 | 2.13x | 90.0 | 3.34x | 335 | 3.96x | 4838 | 3.94x |
| Host iGPU (Vulkan) | 21.0 | 1.61x | 194.9 | 7.24x | 212 | 6.25x | 2240 | 8.51x |

## Memory

| Configuration | Memory |
|---|---|
| VM | `beam.smp` RSS 620 MB inside the guest; the host's VirtualBox process holds 3.2 GB private (the whole guest) |
| Host CPU | 578 MB working set |
| Host Vulkan | 777 MB working set, 803 MB private |

## Reading

- **VM overhead at one thread:** generation is 4% slower than the host, prompt processing 11% slower, first token 33–41% later. The last figure includes NAT and the Elixir server, and the two llama.cpp builds differ, so this is not pure hypervisor cost.
- **Threads matter more than the VM:** the host with 4 threads generates 2.1x faster than the VM.
- **GPU gain:** prompt processing is 7.2x the VM and 2.2x the 4-thread host. Generation (21 tok/s) is *slower* than the 4-thread CPU (28 tok/s). The first requests take about 3 s extra while shaders compile.
