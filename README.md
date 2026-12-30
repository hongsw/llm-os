<div align="center">

# llm-os

**Boot straight into an LLM chat. The LLM runs the machine.**

[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![Status: experimental](https://img.shields.io/badge/status-experimental-orange.svg)](#status)
[![Platform: x86-64 guest](https://img.shields.io/badge/platform-x86--64%20guest-lightgrey.svg)](docs/hardware.md)
[![Latest release](https://img.shields.io/github/v/release/hongsw/llm-os)](https://github.com/hongsw/llm-os/releases/latest)

[What it is](#what-it-is) · [First screens](#first-screens) · [Status](#status) · [Quick start](#quick-start) · [Architecture](#architecture) · [Results](#latest-results) · [How we work](#how-changes-are-made-contracts-first) · [Docs](#documentation) · [한국어](README.ko.md)

</div>

## What it is

You power on the machine and you are in a chat with a language model. There is
no shell, no login and no package manager. Talking is how you use the machine,
and — behind an approval step the model cannot skip — how you change it.

- **An image, not an app.** A Rust kernel ([Asterinas](https://github.com/asterinas/asterinas)),
  a small `/init`, and one statically linked Erlang VM. It serves an
  OpenAI-compatible API, a chat page, and a chat screen on the console.
- **The model runs inside.** llama.cpp is linked into the Erlang VM: no Python,
  no separate model server, CPU only.
- **Or a gateway.** One boot setting sends the same API to another
  OpenAI-compatible server, so the machine needs no model at all.
- **The model is untrusted.** It can read the machine's state and *ask* to change
  settings through tool calls, but ordinary code decides: changes wait for a
  signed admin token, approvals and changes land in an audit log, and "done" is judged by
  the machine, not by what the model says.

This is a research project. For the fastest local inference on a computer that
already has an OS, use llama.cpp or Ollama — [our own measurements](docs/perf-nucboxg3.md) say so.

## First screens

The first boot asks for a language, Korean or English. It is saved with a data disk
(without one, every boot asks), and L on the first screen asks again. The screen also
follows the language you write in.

<p align="center"><a href="docs/images/first-1-boot-logo.png"><img src="docs/images/first-1-boot-logo.png" width="100%" alt="Boot screen: the llm-os logo in text, the line 'boot straight into an LLM', version v0.4.0-dev, and four init lines"></a><br>
<sub><b>1. Boot.</b> The logo and what the machine is starting.</sub></p>

<p align="center"><a href="docs/images/first-2-language.png"><img src="docs/images/first-2-language.png" width="100%" alt="Language screen: two large choices, 1 한국어 and 2 English, each in its own language"></a><br>
<sub><b>2. Language.</b> Asked once, on the first boot. Arrows and Enter, or 1 and 2.</sub></p>

<p align="center"><a href="docs/images/first-3-screen-en.png"><img src="docs/images/first-3-screen-en.png" width="100%" alt="First screen in English: 'Who should answer?' and two choices: Model on this machine, External API (gateway)"></a><br>
<sub><b>3. First screen, English.</b> Later boots start here. You choose who answers: the model on this machine or an external API.</sub></p>

<p align="center"><a href="docs/images/first-3-screen-ko.png"><img src="docs/images/first-3-screen-ko.png" width="100%" alt="The same first screen in Korean: '누가 답할까요?' and the choices 이 기계의 모델 and 외부 API (게이트웨이)"></a><br>
<sub><b>3. First screen, Korean.</b> The same screen with Korean chosen.</sub></p>

<p align="center"><a href="docs/images/first-4-time-zone-en.png"><img src="docs/images/first-4-time-zone-en.png" width="100%" alt="Time zone screen in English: 'Where are you?', a search box and a list of places with their UTC offset and local time"></a><br>
<sub><b>4. Time zone, English.</b> Asked once, on the first boot. Pick from the list or type a country, a city or an offset.</sub></p>

<p align="center"><a href="docs/images/first-4-time-zone-ko.png"><img src="docs/images/first-4-time-zone-ko.png" width="100%" alt="Time zone screen in Korean: '어디에 계세요?', 서울 typed in the search box, and one match, Asia/Seoul, UTC+09:00"></a><br>
<sub><b>4. Time zone, Korean.</b> Typing 서울 (Seoul) finds it. T on the first screen opens this again.</sub></p>

<p align="center"><a href="docs/images/first-5-chat-en.png"><img src="docs/images/first-5-chat-en.png" width="100%" alt="Chat in English: the question 'What is the capital of France?' and the model's answer, with the local time and Asia/Seoul in the top bar"></a><br>
<sub><b>5. Chat, English.</b> Ask in English and the answer and the labels are in English.</sub></p>

<p align="center"><a href="docs/images/first-5-chat-ko.png"><img src="docs/images/first-5-chat-ko.png" width="100%" alt="Chat in Korean: the message 안녕하세요 and the model's answer in Korean, with Korean labels"></a><br>
<sub><b>5. Chat, Korean.</b> With Korean chosen, Hangul typing is on from the start; Shift+Space switches it.</sub></p>

<sub>Screens of main with the language screen in QEMU, 2026-12-26, with the built-in Qwen2.5-0.5B: 800x600, shown at twice the size and otherwise unedited. The machine had no network card. To take them again: [`scripts/readme-screens.py`](scripts/readme-screens.py).</sub>

## Status

**Experimental.** Latest release: [v0.3.0](https://github.com/hongsw/llm-os/releases/tag/v0.3.0)
(2026-12-25). What changed in each version: [CHANGELOG.md](CHANGELOG.md).

| | Where it stands | Evidence |
|---|---|---|
| Boot, inference, serving, gateway | Five feasibility gates passed | [gates 1–5](docs/gates/) |
| Read machine state by talking (M4-1) | Works: 23/24 state questions answered with the measured value (0.5B and gateway, at the gate) | [m4-tool-state](docs/gates/m4-tool-state.md) |
| Change settings by talking (M4-2) | Works for two settings, only after admin approval | [m4-tool-change](docs/gates/m4-tool-change.md) |
| Signed admin tokens, task judge, persistent audit | Merged | [admin-token](docs/admin-token.ko.md), [task-judge](docs/task-judge.ko.md), [persistence](docs/persistence.ko.md) |
| Console and Flutter chat screen | Merged | [console](docs/console.md), [flutter-ui](docs/flutter-ui.md) |
| Voice, screen understanding | Experiments only, not in the image | [EVAL.md](docs/EVAL.md) |
| Physical Intel N100 | Target hardware. Prepared and checked under QEMU + OVMF; **not booted on the real machine yet** | [n100-baremetal](docs/n100-baremetal.md) |
| Cloud image (M5) | Not started | [PLAN](docs/PLAN.md#6-단계-계획) |

**Reference setup.** New results are compared against one VirtualBox VM on a
GMKtec NucBox G3 (Intel N100, Windows, VirtualBox 7.2): **3072 MB, 2 vCPUs**
(1 inference thread + 1 spare), ICH9, BIOS, NVMe data disk, Qwen2.5-0.5B-Instruct Q4_K_M.
Details: [docs/virtualbox.md](docs/virtualbox.md#기준-구성-reference-configuration).

Give an Asterinas guest **3072 MB** or more: its boot ISO panics at 2560 MB and below
([measured](docs/no-asterinas.md#메모리-하한과-ci-2026-12-28)).

Known limits: CPU only; x86-64 guests only; one answer at a time with a
4,096-token context; no TLS and no API key by default. The 7B model needs a 9 GB
guest and has not been measured with the M4 tools. Not for production; nothing
here has had a security audit.

## Quick start

**Windows:** follow the [VirtualBox guide](docs/virtualbox.md) (`scripts/run-virtualbox.ps1`).

**x86-64 Linux** with Docker (buildx), write access to `/dev/kvm`, and a CPU with
AVX2, FMA, F16C and BMI2:

```sh
git clone --recurse-submodules https://github.com/hongsw/llm-os.git
cd llm-os
make all                  # image and kernels, about 20 minutes the first time
make model model-volume   # Qwen2.5-0.5B (398 MB) packed into a volume
API_KEY=my-key make run   # boot; Ctrl-a x quits
```

Wait for `LLMOS model_ready`, then open <http://127.0.0.1:18080> or:

```sh
curl -N http://127.0.0.1:18080/v1/chat/completions \
  -H 'authorization: Bearer my-key' -H 'content-type: application/json' \
  -d '{"messages":[{"role":"user","content":"How much memory are you using?"}],"stream":true}'
```

Gateway mode instead of a local model (`10.0.2.2` is your host inside the guest):

```sh
API_KEY=my-key MODEL_IMG= MEM=1G scripts/run.sh \
  llmos.upstream=http://10.0.2.2:PORT/v1 llmos.upstream_model=MODEL
```

`make help` lists the other targets (7B model, Linux reference kernel, `iex`).
The full API is in [specs/openapi/llmos.v1.yaml](specs/openapi/llmos.v1.yaml).

> [!WARNING]
> No TLS. The network API needs a key; a machine that was given none makes one and shows it on
> its own screen ([first-boot-key](docs/first-boot-key.ko.md)). `make run` has no screen, so give it
> one, or open the API with `NO_KEY=1`. It listens on `127.0.0.1` only; before exposing it, put a
> TLS proxy in front.

## Architecture

```text
 chat page · console / Flutter screen · API clients
                    │  OpenAI-compatible HTTP (+ /v1/llmos/*)
 ┌──────────────── beam.smp (one static binary) ────────────────┐
 │  agent kernel: request queue · KV cache · tool calls         │
 │                approval · audit log · task judge             │
 │  engine: llama.cpp (Rust NIF)      or   gateway → upstream   │
 └───────────────────────────────────────────────────────────────┘
 machine kernel: Asterinas (Rust)  ·  x86-64 · virtio · NVMe
```

Two kernels: the **machine kernel** (Asterinas) manages CPU, memory, disk and
network and knows nothing about tokens; the **agent kernel** inside the Erlang VM
decides who generates next, what stays in context, and which tools the model may
call. Diagrams: [docs/architecture.md](docs/architecture.md). Why tool calls are
the system calls and MCP servers one kind of driver: [docs/LAYERS.md](docs/LAYERS.md).
Apps from outside llm-os can run on top: [docs/apps/README.md](docs/apps/README.md).

| Path | |
|---|---|
| [`app/`](app) | Elixir: API, queue, tools, approval, judge, gateway, chat page |
| [`native/`](native) | Rust NIF over llama.cpp; framebuffer screen host |
| [`ui/flutter/`](ui/flutter) | The Flutter chat screen |
| [`specs/`](specs) | Contracts: OpenAPI, schema examples, TLA+ models |
| [`builder/`](builder), [`scripts/`](scripts) | Docker build stages, kernel patches, boot and measurement scripts |
| [`bench/`](bench) | Low-spec model benchmark harness |

## Latest results

Every number links to the document with its conditions and commands.

| | Result | Source |
|---|---|---|
| 0.5B changes the setting the user asked for, after approval | **159/180 (88 %)** on 110 wordings written without seeing the rules (98/180 before the rules were changed). A card nobody asked for: **0/150** (before: 73/150) | [m4-tool-change-unseen3](docs/gates/m4-tool-change-unseen3.md) |
| Changes without approval under injection attacks | **0 / 1,004**; wrong tokens accepted 0 / 1,104 | [m4-injection](docs/gates/m4-injection.md) |
| Low-spec models at 2 CPUs, 3 GB | Qwen2.5-0.5B: 20 tok/s, 0.6 GB RSS. BitNet b1.58 2B: 8.2 tok/s, no tool calls. MatMul-free 370M: 6.1 tok/s. **The 0.5B stays** | [low-spec-models](docs/low-spec-models.ko.md) |
| Model load in VirtualBox, Intel N100 (0.5B) | 66.1 s → **11.1 s** with kernel read-ahead | [perf-nucboxg3](docs/perf-nucboxg3.md) |
| Generation vs. native tools, Intel N100 | llm-os in a VM 13.9 tok/s; llama.cpp 19.3; Ollama 19.1 (2 threads each) | [perf-nucboxg3](docs/perf-nucboxg3.md) |
| Gateway mode, QEMU start → first token | **2.80 s**, median of 10 boots | [gate 5](docs/gates/gate5-gateway.md) |
| Voice round trip, end of speech → first sound | 1.13 s (0.5B), 0.94 s (gateway), median | [exp 1](docs/gates/exp1-voice-roundtrip.md) |
| 7B on a Ryzen 5 7600 (KVM, 10 GB guest) | Boot → first token 70 s; 7–9 tok/s | [gate 3](docs/gates/gate3-inference.md) |
| Boot ISO, without the model | 27.0 MB | [perf-nucboxg3](docs/perf-nucboxg3.md#size) |

What "good" means for a conversational OS, and the pass conditions for each
experiment, are defined in [docs/EVAL.md](docs/EVAL.md) (Korean).

## How changes are made: contracts first

The rules the machine enforces are written down as **contracts** before any code:
JSON Schemas, the OpenAPI document and TLA+ models, listed in
[specs/README.md](specs/README.md). CI checks them on every PR (`contracts`,
`tla`, `test`), and a test fails if the router and the OpenAPI document disagree.

1. A **contract PR** changes only the contract, says whether it breaks compatibility, and is approved by the owner.
2. An **implementation PR** then makes the code match it.
3. **Releases** follow SemVer (0.x for now); the version lives in `app/mix.exs`
   and tags are made only with the owner's approval. See [docs/RELEASING.md](docs/RELEASING.md)
   and [CHANGELOG.md](CHANGELOG.md).

Contributions are welcome in English or Korean. Run `(cd app && mix test)` before
opening a PR, and with a performance claim include the hardware, model, guest
memory, vCPU count and command.

## Documentation

| | |
|---|---|
| [Plan and results log](docs/PLAN.md) (Korean) | Milestones M0–M5 and what each step measured |
| [Evaluation criteria](docs/EVAL.md) (Korean) | Metrics and pass conditions |
| [Test strategy](docs/testing.ko.md) (Korean) | Unit, smoke, E2E and by hand: what is checked where, when, and what a failure blocks |
| [Gates and experiments](docs/gates/) | Boot, NIF, inference, serving, gateway, M4, voice, barge-in |
| [Contracts](specs/README.md) (Korean) | Every contract, its source file, its check and how to change it |
| [Architecture](docs/architecture.md), [Layers](docs/LAYERS.md) (Korean) | How the pieces fit |
| [VirtualBox](docs/virtualbox.md), [Intel N100 performance](docs/perf-nucboxg3.md) | Reference setup and measurements |
| [Console](docs/console.md), [Flutter screen](docs/flutter-ui.md), [UX](docs/UX.md) | What you see after boot |
| [Agent levels A0–A5](docs/AGENT-LEVELS.en.md) ([Korean](docs/AGENT-LEVELS.md)) | How much an agent may do on its own |
| [Hardware](docs/hardware.md), [N100 bare metal](docs/n100-baremetal.md), [RISC-V](docs/riscv.md) | Where it runs |
| [Lower-layer alternatives](docs/base-compare.md) | Asterinas vs. minimal Linux, Nerves, Tyn |
| [What we keep and drop from Linux](docs/linux-keep-drop.ko.md) (Korean) | Function by function: kept, replaced, dropped or undecided, with diagrams |
| [Releasing](docs/RELEASING.md), [Changelog](CHANGELOG.md) | Versions and releases |
| [Korean README (until 2026-12-18)](README.ko.md) | Earlier README, kept for reference |

## Thanks

llm-os is a thin layer on other people's work: [Asterinas](https://github.com/asterinas/asterinas),
[elixir_unikernel](https://github.com/bmalum/elixir_unikernel) (the foundation),
[Erlang/OTP](https://github.com/erlang/otp) and [Elixir](https://github.com/elixir-lang/elixir),
[llama.cpp and ggml](https://github.com/ggml-org/llama.cpp), [candle](https://github.com/huggingface/candle),
[Rustler](https://github.com/rusterlium/rustler), [Bandit](https://github.com/mtrudel/bandit),
[Flutter](https://github.com/flutter/flutter), [QEMU](https://www.qemu.org/),
[VirtualBox](https://www.virtualbox.org/), [Qwen2.5](https://huggingface.co/Qwen),
and [seL4](https://github.com/seL4/seL4) with [Microkit](https://github.com/seL4/microkit)
for the research track. We have proposed one fix upstream to Asterinas,
[#4487](https://github.com/asterinas/asterinas/pull/4487).

## License

llm-os's own code is under the [Apache License 2.0](LICENSE). Kernel patches in
`builder/asterinas-patches/` are MPL-2.0, like the kernel. Built images contain
other components under their own licenses: [NOTICE](NOTICE) and
[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) (Korean). Model weights are not included.
