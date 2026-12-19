<div align="center">

# llm-os

**Boot straight into an LLM.**

A machine image with no shell and no package manager. Its only interface is an LLM API.

[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![Status: experimental](https://img.shields.io/badge/status-experimental-orange.svg)](#status-and-limitations)
[![Platform: x86-64 guest](https://img.shields.io/badge/platform-x86--64%20guest-lightgrey.svg)](docs/hardware.md)
[![Latest release](https://img.shields.io/github/v/release/hongsw/llm-os)](https://github.com/hongsw/llm-os/releases/latest)

[Quick start](#quick-start) · [Numbers](#measured-numbers) · [Architecture](#architecture) · [Isolation](#isolation-and-sandboxing) · [Limitations](#status-and-limitations) · [Roadmap](#roadmap) · [한국어](README.ko.md)

<p><a href="docs/images/virtualbox-v020-window-en.png"><img src="docs/images/virtualbox-v020-window-en.png" width="100%" alt="One boot of llm-os v0.2.0 on a GMKtec NucBox G3, captured from the host's screen. Left: the Oracle VirtualBox 7.2 window of the VM with the guest serial console ending in model_ready. Middle: the chat page served by the guest, answering two English questions with Qwen2.5-0.5B; the page's own labels are in Korean. Right: a PowerShell window on the host with the hardware, the boot ISO size and the boot times read in that run."></a></p>

<sub>One real boot in VirtualBox on a GMKtec NucBox G3 (Intel N100, 4 cores, 15.7 GiB), captured from the host's screen on 2026-12-18. Guest: 3 vCPUs, 3072 MB, no GPU passthrough (inference on the CPU, 2 threads). Boot ISO: 26,996,736 bytes, the release file. From power-on: HTTP up at 33.9 s, model ready at 49.2 s, first answer token at 51.3 s, including GRUB's 5 s menu wait. Log and method: <a href="docs/virtualbox.md#window-captures-2026-12-18">docs/virtualbox.md</a>.</sub>

</div>

## What it is

- **An image, not an app.** A Rust kernel ([Asterinas](https://github.com/asterinas/asterinas)), a small `/init` and one statically linked Erlang VM. Power on, and it serves an OpenAI-compatible API and a chat page.
- **Inference is inside.** llama.cpp is linked into the Erlang VM, so there is no separate model server and no Python. It runs on the CPU.
- **Or a gateway.** One boot setting sends the same API to another OpenAI-compatible server instead. That mode needs no model on the machine.

This is what a boot looks like, from [the console of v0.2.0](docs/images/virtualbox-v020-ready.png) on the same machine (shortened; `uptime` is in seconds):

```text
[init] elixir_unikernel init, uptime 1.291 s
[init] data: /dev/nvme0n1 mounted on /data (ext2, rw, label llmos-qwen05b)
[init] exec /rel/erts-17.1/bin/beam.smp (app mode, on exit: reboot)
LLMOS listening port=8080 uptime=4.74
LLMOS model_ready uptime=16.24 load_ms=11606
```

On a machine with a screen and a keyboard, the console now goes further: an `llm-os` logo and aligned stage lines, then, on the first boot, a question (an OpenAI-compatible API, or the model on the data disk), and after that a text chat right on the console. The choice is saved on the data disk, so later boots go straight to the chat. See [docs/console.md](docs/console.md). When the image carries the Flutter screen (the default build) and there is a framebuffer, that screen is drawn by Flutter instead, and the text console is the fallback (`llmos.ui=console` forces it): [docs/flutter-ui.md](docs/flutter-ui.md).

<p align="center"><img src="docs/images/console-vbox-chat-api.png" width="60%" alt="The llm-os console in VirtualBox: logo, boot lines, the first-screen choice, a local answer and an API answer typed on the PS/2 keyboard."></p>

## Why

A machine that only serves a model carries a lot it never uses: a shell, a package manager, a general-purpose userland. llm-os starts from the other end and asks how little has to be there, and what becomes possible when one small codebase controls everything from boot to the next token.

- **Less to run.** No shell to log in to and no packages to update. To change the machine, you boot a new image.
- **Control over the expensive parts.** In a CPU-only agent, the time goes into re-reading prompts and generating tokens, not into network hops. With the 7B model, re-reading 1,000 tokens takes about 28 seconds (calculated from measured speed). Owning the KV cache, the request queue and cancellation is what lets us work on that. [LAYERS.md](docs/LAYERS.md) has the reasoning, in Korean.
- **The conversation speaks your language.** The chat is part of the OS, not of one web page, so its language follows what you say: write "안녕하세요" and the replies and the page's labels (and the console's prompts) switch to Korean. No browser locale, no language menu. See [UX.md](docs/UX.md).
- **The LLM as a resource, not as the kernel.** A model can be talked into things, so it must not enforce rules. In this design the model is like a CPU running untrusted code, and ordinary deterministic code decides what it may do.

This is a research project. If you want the fastest local inference on a computer that already has an operating system, use llama.cpp or Ollama directly. [Our own measurements](#against-native-tools-on-the-same-computer) say so too.

## Measured numbers

Every number below comes from the linked document, which has the conditions and the commands. The setups differ, so compare within a block, not across blocks.

| | Result | Source |
|---|---:|---|
| **Built-in inference, Qwen2.5-7B Q4_K_M** <br> *Ryzen 5 7600, KVM, 10 GB guest, 2–6 vCPUs* | | |
| Boot → first token (guest uptime) | 70 s | [Gate 3](docs/gates/gate3-inference.md) |
| Generation | 7–9 tok/s | [Gate 3](docs/gates/gate3-inference.md) |
| Prompt processing | 17–38 tok/s | [Plan, section 8](docs/PLAN.md#8-1단계-결과-2026-12-13) |
| First token in an ongoing chat (6 vCPUs) | about 0.6 s | [Gate 4](docs/gates/gate4-serving-chat.md) |
| **Built-in inference, Qwen2.5-0.5B Q4_K_M** <br> *same host, 2 GB guest, 2 vCPUs* | | |
| Boot → first token (guest uptime) | 7.7 s | [Gate 3](docs/gates/gate3-inference.md) |
| Generation | 53 tok/s | [Gate 3](docs/gates/gate3-inference.md) |
| **Gateway mode** <br> *same host, 1 GB guest, 2 vCPUs, vLLM as upstream* | | |
| QEMU start → first token at the client | **2.80 s** median of 10 boots (2.68–5.17) | [Gate 5](docs/gates/gate5-gateway.md) |
| Start of response once warm, gateway vs. direct | 3–24 ms vs. 2 ms | [Gate 5](docs/gates/gate5-gateway.md) |
| **Size, without the model** | | |
| v0.2.0 boot ISO | 27.0 MB | [NucBox G3](docs/perf-nucboxg3.md#size) |
| Kernel + initramfs in that ISO | 6.1 MB + 15.9 MB | [NucBox G3](docs/perf-nucboxg3.md#size) |

Almost all of the 7B boot time is loading the model. The 70 seconds predates a kernel [read-ahead patch](builder/asterinas-patches/README.md) that cut the 0.5B load from 66.1 s to 11.1 s in VirtualBox. The 7B model has not been measured with it yet. Loading also varies: a repeat run from cold took [129 seconds](docs/gates/gate3-inference.md) for the load alone.

### Against native tools on the same computer

Intel N100, Qwen2.5-0.5B Q4_K_M, the same model file and the same questions. llm-os runs inside a VirtualBox VM. The others run directly on Windows.

| | Generation | Prompt | First token, short question | Start → first response |
|---|---:|---:|---:|---:|
| llm-os v0.2.0, 2 threads (VM) | 13.9 tok/s | 35.2 tok/s | 1,036 ms | 38.4 s |
| llama.cpp, 2 threads | 19.3 tok/s | 50.6 tok/s | 604 ms | 1.7 s |
| Ollama, 2 threads | 19.1 tok/s | 48.8 tok/s | 639 ms | 3.5 s |
| Ollama, default (4 threads) | 22.5 tok/s | 84.5 tok/s | 442 ms | 3.2 s |

The last column is not equal work. llm-os starts from VM power-on and includes firmware and a 5-second GRUB menu, while the others start as a process on a running system. Treat speed differences under about 20% as noise. The [full report](docs/perf-nucboxg3.md) has more configurations, including an integrated GPU.

## Quick start

You need an **x86-64 Linux host** with Docker (buildx), write access to `/dev/kvm`, and a CPU with AVX2, FMA, F16C and BMI2. QEMU is optional: without it, the scripts run QEMU in a container.

On Windows, follow the [VirtualBox guide](docs/virtualbox.md) instead.

### 1. Build

```sh
git clone --recurse-submodules https://github.com/hongsw/llm-os.git
cd llm-os
make all        # the image and both kernels, about 20 minutes the first time
```

### 2a. Run with built-in inference

```sh
make model model-volume     # download Qwen2.5-0.5B (398 MB) and pack it into a volume
make run                    # boot; Ctrl-a x quits
```

Wait for `LLMOS model_ready` on the console, then open <http://127.0.0.1:18080> or call the API from another terminal:

```sh
curl -N http://127.0.0.1:18080/v1/chat/completions \
  -H 'content-type: application/json' \
  -d '{"messages":[{"role":"user","content":"What is a unikernel?"}],"stream":true}'
```

For the 7B model, the guest gets 10 GB of memory and 6 vCPUs:

```sh
make model-7b model-volume-7b     # 4.7 GB download
make run-7b
```

### 2b. Or run as a gateway

No model download. Point it at any OpenAI-compatible server. Replace `PORT` and `MODEL` with your own. Inside the guest, `10.0.2.2` is your host.

```sh
MODEL_IMG= MEM=1G scripts/run.sh \
  llmos.upstream=http://10.0.2.2:PORT/v1 llmos.upstream_model=MODEL
```

The same `curl` command and chat page work unchanged. Gateway mode is newer than v0.2.0, so build it from source as above. We measured it with vLLM. [Gate 5](docs/gates/gate5-gateway.md) lists every setting, how to pass an upstream API key without putting it on the command line, and what has not been confirmed, including chat through Ollama.

### The API

| Route | |
|---|---|
| `POST /v1/chat/completions` | OpenAI-compatible. Streams over SSE with `"stream": true` |
| `GET /v1/models` | The loaded model, or the upstream's list |
| `GET /v1/llmos/status` | Model state, memory and uptime |
| `GET /v1/llmos/tools` | The built-in tools a request can name in `tools` |
| `GET /healthz` | Is the server up? |
| `GET /` | Built-in chat page |

> [!WARNING]
> There is no authentication by default and no TLS. `make run` listens on `127.0.0.1` only. Before exposing it, set [an API key](docs/gates/gate4-serving-chat.md) and put a TLS reverse proxy in front.

## Architecture

Diagrams of the layers, the boot sequence, the modules, the backend choice and what runs on each architecture: [docs/architecture.md](docs/architecture.md) (Mermaid, in Korean).

Apps built elsewhere run on top of llm-os as packages on the data disk or in the image: an OTP app inside the BEAM, an executable, and/or a Flutter screen listed on the home screen. They use the same OpenAI-compatible API. The contract for app developers: [docs/apps/README.md](docs/apps/README.md) (Korean), with the example [`examples/apps/hello`](examples/apps/hello).

There are two kernels, and it helps to keep them apart. The **machine kernel** (Asterinas) manages CPU time, memory pages, disk and network, and knows nothing about tokens. The **agent kernel** runs inside the Erlang VM and manages the model: who generates next, what stays in context, and which tools the model may call. So far that means three read-only tools.

```mermaid
flowchart TB
    UI["Chat page · API clients"]
    subgraph VM["beam.smp: one static binary"]
        API["HTTP API · Bandit"]
        subgraph AK["Agent kernel"]
            Q["Request queue"]
            KV["Context · KV cache"]
            SYS["Tool calls"]
            PERM["Permission checks"]
            DRV["Built-in tools: 3, read-only"]
            MCP["MCP client"]
        end
        ENG["llama.cpp · Rust NIF"]
        GW["Gateway"]
    end
    MK["Machine kernel: Asterinas"]
    HW["x86-64 · virtio · NVMe"]
    UP["Upstream LLM server"]

    UI --> VM
    API -->|built-in| Q --> KV --> ENG
    API -->|gateway| GW -->|HTTP| UP
    API --> SYS --> DRV
    SYS -.-> PERM
    SYS -.-> MCP
    VM --> MK --> HW

    classDef planned stroke-dasharray: 5 5
    class PERM,MCP planned
```

Boxes with a dashed outline do not exist yet.

### How it maps to an operating system

| In an operating system | In llm-os | Today |
|---|---|---|
| CPU | The inference engine, built in or upstream | Works |
| Untrusted user code | The tokens a model produces | – |
| Scheduler | Request queue | Partly: first come, first served, one at a time |
| Memory | Context window and KV cache | Partly: one 4,096-token context, shared prefixes reused |
| File system | Model volume (ext2) | Partly: reads models and key files |
| Processes and init | BEAM processes under a supervisor | Partly: no session processes |
| System calls | Tool calls, with permission checks | Partly: [three read-only tools](docs/gates/m4-tool-state.md), no permission checks yet |
| Device drivers | Built-in tools and MCP servers | Partly: memory, uptime and model tools; no MCP servers |
| Shell | The agent loop | Planned |

Why MCP is a driver and not a system call, and where each comparison breaks down, is in [LAYERS.md](docs/LAYERS.md) (Korean).

### Repository layout

| Path | |
|---|---|
| [`app/`](app) | Elixir app: API, request queue, gateway, chat page |
| [`native/`](native) | Rust NIF and a thin C++ layer over llama.cpp |
| [`builder/`](builder) | Docker build stages and [kernel patches](builder/asterinas-patches/README.md) |
| [`scripts/`](scripts) | Build, boot, test and measurement scripts |
| [`examples/apps/`](examples/apps) | Example app for the [app extension point](docs/apps/README.md) (Korean) |
| [`microkit/`](microkit) | Separate seL4 Microkit experiment |
| `upstream/elixir_unikernel` | Unmodified submodule: static Erlang build, `/init`, kernel patches |

## Isolation and sandboxing

Most sandboxes let you run arbitrary code and then fence it in. llm-os mostly works the other way: the machine runs one fixed program, and there is nothing else on it to run.

### What llm-os uses, layer by layer

| Layer | How it isolates | Status |
|---|---|---|
| Virtual machine | The whole system is a guest under KVM or VirtualBox. The launch scripts forward one port, to the host's loopback address | Works |
| Image | The root file system is [read-only](docs/PLAN.md) and `/tmp` is in memory. Only the data volume survives a reboot | Works |
| Kernel | Asterinas is written in Rust and [confines `unsafe` code to its framework](docs/architecture-m2.md) | Works |
| User space | No shell and no other programs to start. No `dlopen`, so [native code is fixed at build time](docs/gates/gate2-static-nif.md) | Works |
| API | Optional bearer key. In gateway mode, [client credentials are not passed upstream](docs/gates/gate5-gateway.md) | Works |
| Tool calls | [An allowlist and signed admin tokens](docs/PLAN.md), checked in [one place the model cannot skip](docs/LAYERS.md) | **Planned**. Today's [built-in tools](docs/gates/m4-tool-state.md) only read state |
| Components | seL4 Microkit protection domains that hold only the capabilities they are given | **Research**, not in the image |

The Microkit track has shown [two domains exchanging only the signal they were allowed to](docs/gates/m2-microkit-environment.md) under QEMU. The repository also has [a test for a serial driver](microkit/poc/README.md) that alone owns the COM2 port and its interrupt. The test removes that capability and expects access to be refused. Its output log is not in the repository yet.

Where the isolation stops today:

- Erlang processes contain faults, not attackers. All code in the Erlang VM shares one trust boundary, and a crash in llama.cpp takes the whole VM down.
- The data volume is mounted read-write, and the launch scripts do not filter outbound traffic.
- `make iex` boots the same image to an Elixir prompt for development. Whoever controls the kernel command line controls the machine.
- Nothing here has had a security audit.

### Next to common sandboxes

| | Boundary | Made for | Relation to llm-os |
|---|---|---|---|
| **llm-os** | A virtual machine with one fixed program | Serving a model | – |
| [Firecracker](https://github.com/firecracker-microvm/firecracker) | A microVM on KVM with few devices | Containers and functions from many tenants | The same kind of boundary, from the host side. llm-os has not been tested on it |
| [Kata Containers](https://github.com/kata-containers/kata-containers) | A lightweight VM | Container workloads | Not used |
| [gVisor](https://github.com/google/gvisor) | An application kernel in user space | Existing Linux containers | Not used |
| WebAssembly runtimes such as [Wasmtime](https://docs.wasmtime.dev/security.html) | A language-level sandbox. Code reaches only what it is given | Untrusted modules inside a program | Not used |
| [seL4](https://github.com/seL4/seL4) | A formally verified microkernel with capabilities | Separating components in one machine | The base of the research track |

These are not substitutes for each other. llm-os cannot run code that an agent writes. If your agent needs that, run the code in one of the sandboxes above and keep the model here.

## Status and limitations

llm-os is experimental. It boots, serves and holds multi-turn chats under QEMU/KVM and VirtualBox, and the five feasibility gates have passed: [boot](docs/gates/gate1-upstream-boot.md), [static NIF](docs/gates/gate2-static-nif.md), [inference](docs/gates/gate3-inference.md), [serving](docs/gates/gate4-serving-chat.md) and [gateway](docs/gates/gate5-gateway.md). Do not run it in production.

What to know before you try it:

- **CPU only.** The guest has no GPU driver. To use a GPU, run the model elsewhere and use gateway mode.
- **x86-64 guests only.** ARM machines, including Apple silicon, [are not supported](docs/hardware.md). Booting on physical hardware has not been tested.
- **Needs a lot of memory.** The 4.68 GB model needs a 9 GB guest and crashes at 8 GB. The Linux reference kernel runs it in 6 GB.
- **One answer at a time.** Built-in inference queues up to 8 requests, then returns `429`. Two alternating conversations push each other out of the KV cache.
- **Context is 4,096 tokens by default.** Longer input gets an error. The client has to trim old turns.
- **Text only, and only read-only tools.** The machine runs [three tools itself](docs/gates/m4-tool-state.md): memory, uptime and model. None of them changes anything. Other tools in a request go back to the client as `tool_calls`. Requests with tools are not streamed token by token: the final answer is sent at once. Built-in inference drops images sent along with text without an error.
- **The chat page is in Korean**, has no field for an API key and does not use tools. Tools work through the API only.
- **The first network use after boot takes about 0.7 s.** We do not know why yet.

## Roadmap

Of these, only the first step of M4 exists in the image so far. Items have exit criteria rather than dates.

| | What | Done when |
|---|---|---|
| **Operate by talking** (M4) | The model reads its own machine's state through tool calls, then changes settings behind an allowlist and signed admin tokens | "How much memory are you using?" is answered with the measured value. **Step 1, reading state, works:** [23 of 24 state questions](docs/gates/m4-tool-state.md) answered with the measured value, both by the 0.5B model and in gateway mode with a 3B model upstream, with no false "done" reports. 7B not measured. Changing settings, the allowlist and admin tokens are not started |
| **Voice** | Speak and listen through the browser first, and stop when interrupted | Every stage from end of speech to first sound is timed |
| **Screen** | Reject images honestly, then answer questions about a screen | It never claims to have seen an image it did not get |
| **Faster agents** | Share KV prefixes, decide without long outputs, schedule by turn | Measured against today's engine |
| **Cloud** (M5) | An EC2 image | Cold boot to first token, published |

Three experiments come first because their results decide the rest. [EVAL.md](docs/EVAL.md) defines their metrics and pass conditions (Korean). The first two have run for the 0.5B model and gateway mode, with speech models on the host. The 7B model is deferred for lack of memory on the test machine.

| Experiment | Result so far |
|---|---|
| [1. Voice round trip](docs/gates/exp1-voice-roundtrip.md) | End of speech to first sound: 1.13 s (0.5B) and 0.94 s (gateway), median. The slowest step is deciding that the user has stopped talking, not the model |
| [2. Interruption and cancellation](docs/gates/exp2-barge-in.md) | Speech stops 0.50 s after an interruption, median. With the 0.5B model, interrupting while a 2,048-token prompt is processed delays the next answer by 5.4 s (median), because the guest does not notice the dropped connection until the prompt is processed. A rule that listens only for voice also stops for "uh-huh" and background talk |
| 3. One screenshot, as text or as an image | Not started |

A separate research track looks at running the control plane on [seL4 Microkit](docs/architecture-m2.md) for stronger isolation. So far, [AtomVM restarts a failed child process](microkit/atomvm/README.md) there under QEMU. It does not serve a model.

## Related projects

| | llm-os | [llamafile](https://github.com/mozilla-ai/llamafile) | [cllm](https://github.com/local-llm-net/cllm) | [elixir_unikernel](https://github.com/bmalum/elixir_unikernel) |
|---|---|---|---|---|
| What you get | A bootable image that serves an LLM | One executable with a model runner | A bare-metal C unikernel with an HTTP server | A bootable image for any Elixir release |
| Runs on | A virtual machine | An existing OS | x86, no OS | A virtual machine or EC2 |
| LLM inference | llama.cpp, CPU | llama.cpp | [Not linked in yet](https://github.com/local-llm-net/cllm#current-status) | Not its purpose |
| Size without a model | 27.0 MB ISO | 367 MB | 56,820-byte kernel | [About 15 MB](https://github.com/bmalum/elixir_unikernel#readme) |
| License | Apache-2.0 | Apache-2.0 | MIT | Apache-2.0 |

llm-os, llamafile and cllm sizes were [measured in December 2026](docs/perf-nucboxg3.md#size). llm-os is built on elixir_unikernel and adds the inference engine, the API and the gateway.

Nearby, but different: [Unikraft](https://github.com/unikraft/unikraft) builds unikernels for general applications, and [llm.asm](https://github.com/alesha-pro/llm.asm) boots from UEFI and runs a model on one specific GPU, in assembly. We have not measured either.

## Documentation

| | Language |
|---|---|
| [Performance on an Intel N100](docs/perf-nucboxg3.md): llm-os, llama.cpp, Ollama, llamafile | English |
| [VirtualBox on Windows](docs/virtualbox.md) | English |
| [The Flutter screen](docs/flutter-ui.md): the GUI drawn straight on the framebuffer, release AOT engine, VirtualBox captures | Korean |
| [The console](docs/console.md): boot screen, first screen, chat, keyboard input (the fallback screen) | English, Korean summary |
| [Kernel patches](builder/asterinas-patches/README.md) and [Asterinas upstream notes](docs/asterinas-upstream-validation.md) | English |
| [Plan and phase 1 results](docs/PLAN.md) | Korean |
| [Architecture diagrams](docs/architecture.md): layers, boot sequence, modules, backend choice, per-architecture support | Korean |
| [Layers](docs/LAYERS.md): what is the kernel, the driver and the shell | Korean |
| [Evaluation criteria](docs/EVAL.md) and [the research behind them](docs/research/conversational-os-evaluation.md) | Korean |
| Experiments: [voice round trip](docs/gates/exp1-voice-roundtrip.md), [interruption and cancellation](docs/gates/exp2-barge-in.md), [reading machine state through tool calls](docs/gates/m4-tool-state.md) | Korean |
| [Agent levels A0–A5](docs/AGENT-LEVELS.en.md): how much an agent may do on its own, and how to test it | English, [Korean](docs/AGENT-LEVELS.md) |
| [Hardware tiers](docs/hardware.md) and [Raspberry Pi Zero results](docs/pi-zero-benchmark.md) | Korean |
| [Previous README](README.ko.md) | Korean |

## Contributing

Issues and pull requests are welcome, in English or Korean. Useful places to start:

- **Measure it on your hardware.** 14B and 32B models on a CPU with enough memory are [untested](docs/hardware.md), and so is loading the 7B model with the read-ahead patch.
- **Find a cause.** The extra memory Asterinas needs and the slow first network use are both open questions.
- **Translate** a document or the chat page into English.

Before opening a pull request, run the tests that fit your change:

```sh
(cd app && mix test)                                  # needs Elixir 1.18+, no VM

MEM=2G SMP=2 scripts/boot-test.sh g3 120 \
  "LLMOS selftest done" llmos.selftest=1              # boot and generate, needs the 0.5B volume

python3 scripts/chat-test.py http://127.0.0.1:18080   # three-turn chat against a running guest
```

With a performance claim, include the hardware, model, guest memory, vCPU count and the command you ran. If something did not work, say that too: the documents here do.

## Special thanks

llm-os is a thin layer on top of other people's work.

| Project | What it does here |
|---|---|
| [Asterinas](https://github.com/asterinas/asterinas) | **The kernel.** A Linux-compatible kernel in Rust, and the reason this image has no Linux in it |
| [elixir_unikernel](https://github.com/bmalum/elixir_unikernel) | The foundation: static Erlang build, `/init` and the first set of kernel patches |
| [Erlang/OTP](https://github.com/erlang/otp) and [Elixir](https://github.com/elixir-lang/elixir) | The one program that runs: processes, supervision, networking and TLS |
| [llama.cpp and ggml](https://github.com/ggml-org/llama.cpp) | The default inference engine |
| [candle](https://github.com/huggingface/candle) and [tokenizers](https://github.com/huggingface/tokenizers) | The first inference engine, still selectable for small models |
| [Rustler](https://github.com/rusterlium/rustler) | Connects Rust and Elixir |
| [Bandit](https://github.com/mtrudel/bandit), [Plug](https://github.com/elixir-plug/plug) and [Mint](https://github.com/elixir-mint/mint) | The HTTP server and the gateway's client |
| [musl](https://musl.libc.org/), [OpenSSL](https://github.com/openssl/openssl) and [Alpine Linux](https://alpinelinux.org/) | The static C library, the cryptography and the build environment |
| [QEMU](https://www.qemu.org/), [KVM](https://linux-kvm.org/) and [VirtualBox](https://www.virtualbox.org/) | Where llm-os boots and is measured |
| [Qwen2.5](https://huggingface.co/Qwen) | The models it serves, and [bartowski's](https://huggingface.co/bartowski/Qwen2.5-7B-Instruct-GGUF) 7B quantization |
| [seL4](https://github.com/seL4/seL4), [Microkit](https://github.com/seL4/microkit), [AtomVM](https://github.com/atomvm/AtomVM) and [Gleam](https://github.com/gleam-lang/gleam) | The research track |

**Giving back.** We have proposed one fix to Asterinas, [#4487: enforce `PATH_MAX` in `make_abs_path`](https://github.com/asterinas/asterinas/pull/4487), with a regression test. It was still open on 2026-12-18. [Upstream notes](docs/asterinas-upstream-validation.md) keep track of what was submitted and what was only a local experiment.

## License

llm-os's own code is under the [Apache License 2.0](LICENSE). The kernel patches in `builder/asterinas-patches/` are under MPL-2.0, like the kernel they change. Built images contain other components under their own licenses, listed in [NOTICE](NOTICE) and, with versions, sources and what distribution requires (including the GPL/LGPL/MPL source obligations and the boundary for apps that run on llm-os), in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) (Korean). Model weights are not included.
