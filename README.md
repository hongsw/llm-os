# llm-os

**최신 버전: [v0.2.0](https://github.com/hongsw/llm-os/releases/tag/v0.2.0)** — 부팅 ISO·커널·initramfs를 릴리즈에서 받을 수 있다(모델 파일은 별도). VirtualBox의 2스레드 멈춤을 고쳐 **2스레드가 기본값**이고, 모델 로드가 66.1초에서 11.1초로 줄었다.

Windows / VirtualBox 7.2 small-model validation: see [docs/virtualbox.md](docs/virtualbox.md).

전원을 넣으면 곧바로 LLM을 서빙하는 머신 이미지. [elixir_unikernel](https://github.com/bmalum/elixir_unikernel) 기반: Asterinas 커널(Rust) + 정적 링크된 `beam.smp` 하나. 셸도 패키지 관리자도 없고, 추론 엔진(llama.cpp, candle)은 Rust NIF로 `beam.smp` 안에 들어 있다.

현재 상태(2026-12-13): 1단계 타당성 게이트 4개 통과. Qwen2.5-7B-Instruct(Q4_K_M)를 KVM 게스트에서 CPU로 서빙한다. 생성 7~9 tok/s, 부팅 후 68초에 준비, 게스트 메모리 9 GB 이상.

## Microkit AtomVM 프로세스 복구 실증

x86-64 seL4/Microkit QEMU에서 하나의 AtomVM `GlobalContext`를 부팅해, 커스텀 Erlang supervisor(PID 1)가 자식 PID 2의 `req-1` 응답 뒤 의도적 종료의 `DOWN`을 받고 자식 PID 3으로 교체해 `req-2` 응답을 받는 것을 확인했다. Gleam `respond(String) -> String`은 각 요청에 `reply:` 접두 응답을 만들며, 실제 시리얼에는 [`DOWN`과 새 PID](microkit/atomvm/evidence/serial-actual-2026-12-14.log#L88-L91) 및 [서비스·supervisor 소스](microkit/atomvm/gleam/src/service.gleam)와 [재현 명령](microkit/atomvm/README.md)이 있다.

이 실증은 요청 사이 자식 종료 뒤 교체만 다룬다. 진행 중 요청의 재시도, 상태 보존, LLM 장애 복구, 복구 지연, 또는 추론 성능 향상을 검증한 결과는 아니다.

- 기획서와 1단계 결과: [docs/PLAN.md](docs/PLAN.md)
- 게이트별 기록(실측값, 재현 명령): [1 부팅](docs/gates/gate1-upstream-boot.md) · [2 정적 NIF](docs/gates/gate2-static-nif.md) · [3 추론](docs/gates/gate3-inference.md) · [4 서빙 + 채팅](docs/gates/gate4-serving-chat.md)
- 하드웨어 티어: [docs/hardware.md](docs/hardware.md)

## Asterinas와의 차이

llm-os는 [Asterinas](https://github.com/asterinas/asterinas) 커널 위에 올라가지만, 목적이 다르다. Asterinas는 범용 OS 커널이고, llm-os는 그 위에 LLM 서빙만 얹은 머신 이미지다.

| | [Asterinas](https://github.com/asterinas/asterinas) (업스트림) | llm-os |
|---|---|---|
| 목적 | 프로덕션급 메모리 세이프 리눅스 대안 — 범용 OS 커널 | 전원을 넣으면 바로 LLM을 서빙하는 전용 머신 이미지(어플라이언스) |
| 구성 | Rust 커널(framekernel) + OSTD/OSDK 툴킷. 리눅스 호환, 시스템 콜 240개 이상 | OS 이미지: Asterinas 커널(elixir_unikernel 경유) + 정적 `beam.smp` + Elixir 앱 + Rust NIF 추론(llama.cpp/candle) |
| 인터페이스 | 셸 + 일반 사용자 공간(AsterNixOS에서 패키지 설치 가능) | 셸·패키지 관리자 없음. 유일한 인터페이스는 OpenAI 호환 LLM API + 내장 채팅 페이지 |
| 이미지 크기 / 부팅 | 커널 + 작은 initramfs로 셸까지 부팅(업스트림 README에 크기·부팅 시간 수치 없음) | 부팅 ISO 27.0 MB(모델 제외; 커널 6.1 MB + initramfs 15.9 MB). 기동→첫 응답 38.4초(VM 전원 포함, 0.5B, 2스레드); 게스트 uptime 기준 `model_ready` 15.3초([성능 측정](docs/perf-nucboxg3.md)) |
| 아키텍처 | x86-64(Tier 1), x86-64 TDX·ARM64·RISC-V 64(Tier 2), LoongArch 64(Tier 3) | x86-64 게스트 전용(지금). Asterinas가 지원하는 RISC-V 64·ARM64 게스트 포팅은 아직 없음([하드웨어 티어](docs/hardware.md)) |
| 추론 | 없음 — 커널이므로 워크로드 로딩은 사용자 몫 | CPU 추론 내장: Qwen2.5-7B Q4_K_M 7~9 tok/s, 0.5B 13.9 tok/s(VM 2스레드) |
| 라이선스 | MPL-2.0(소스 + 문서) | 저장소에 LICENSE 파일 없음. [NOTICE](NOTICE)에 구성 요소별 표기(업스트림 elixir_unikernel Apache-2.0, llama.cpp MIT) |
| 7B 모델용 메모리 | 해당 없음(커널만) | 게스트 RAM 9 GB 이상(측정은 10 GB)([게이트 3](docs/gates/gate3-inference.md)) |

## 비슷한 프로젝트와의 비교

llm-os의 위치는 [elixir_unikernel](https://github.com/bmalum/elixir_unikernel) 위에 LLM 서빙만 얹은 부팅→서빙 머신 이미지다. 현재 제품은 Asterinas 커널 + 정적 `beam.smp`이며, 다음 마일스톤 방향은 [M2 설계](docs/architecture-m2.md)에서 고른 seL4/Microkit + AtomVM(부트스트랩 런타임) 경로다 — AtomVM 프로세스 복구는 실증됐지만 LLM 서빙 이식은 아직 후속 단계이지 지금의 기본값이 아니다.

커널 자체인 Asterinas와의 비교는 바로 위 [Asterinas와의 차이](#asterinas와의-차이) 섹션에 있으니 여기서는 반복하지 않는다.

| | llm-os | [elixir_unikernel](https://github.com/bmalum/elixir_unikernel) | [cllm](https://github.com/local-llm-net/cllm) | [llamafile](https://github.com/mozilla-ai/llamafile) | [Ollama](https://github.com/ollama/ollama) | [llama.cpp](https://github.com/ggml-org/llama.cpp) |
|---|---|---|---|---|---|---|
| 무엇인가 | 전원→LLM 서빙 머신 이미지(부팅 ISO). Asterinas 커널 + 정적 `beam.smp` + Elixir 앱/Rust NIF | Elixir 머신 이미지 빌드 기반(추론 없음). `mix release`가 곧 15 MB대 이미지 | x86 베어메탈 C Multiboot 유니커널 — 커널이 곧 앱 | llama.cpp + Cosmopolitan Libc 단일 실행 파일 배포 프레임워크 | 로컬 LLM 런타임/서버. 모델 관리 CLI·REST API 제공 | C/C++ LLM 추론 엔진. 라이브러리·CLI·`llama serve` 서버 포함 |
| 부팅·실행 방식 | VM 게스트(QEMU/KVM·VirtualBox에서 검증). 베어메탈 실측은 미확인 | QEMU·EC2 게스트(Asterinas 커널 위) | 베어메탈 또는 QEMU에서 Multiboot로 직접 부팅 | 기존 OS 위에서 실행(설치 없음) | 기존 OS 위 서버(macOS·Windows·Linux·Docker) | 기존 OS 위 프로세스(릴리스 바이너리·Docker·소스 빌드) |
| 셸·패키지 관리자 | 없음. 인터페이스는 OpenAI 호환 API + 채팅 페이지만 | 런타임 셸·패키지 관리자 없음. 개발용 부팅은 IEx 콘솔 | 없음 — OS·컨테이너·사용자 공간 자체가 없음 | 자체는 없음 — 호스트 OS 셸에서 실행하고 설치가 불필요 | 호스트 셸용 `ollama` CLI가 모델 설치·실행을 담당 | 호스트 셸용 CLI 도구. 패키지 관리자는 없고 바이너리·Docker·소스로 설치 |
| 로컬 추론 내장? | 있음 — llama.cpp(7B)·candle(0.5B까지)을 정적 NIF로 링크, CPU 전용 | 없음 — 추론 엔진은 포함되지 않고 샘플 앱은 echo 서버 등 | 아직 없음 — llama.cpp가 커널에 연결되지 않았고 추론 엔드포인트는 골격 | 있음 — 내장 llama.cpp. 이 기계 측정은 CPU(`--gpu disable`) | 있음 — llama.cpp 백엔드 ([지원 백엔드](https://github.com/ollama/ollama/blob/main/README.md#supported-backends)) | 있음 — 엔진 자체가 추론기. 넓은 하드웨어에서 최소 설정으로 돌리는 것을 표방 |
| 이 기계 실측 (NucBox G3, Qwen2.5-0.5B Q4_K_M) | 13.9 tok/s (VM 2스레드), 부팅 ISO 27.0 MB(모델 제외), 전원→첫 응답 38.4초 | 미측정 — 추론이 없어 tok/s 해당 없음. 업스트림 README 실측은 이미지 9.4 MB + 커널 5.8 MB, IEx 프롬프트까지 3~4초(QEMU TCG) | tok/s 없음(추론 미구현). `/health`까지 22.0초, 채팅 응답 없음; 커널 56,820 B | 16.5 tok/s (CPU 2스레드), 실행→첫 응답 1.9초, 실행 파일 367 MB | 19.1 tok/s (CPU 2스레드), 실행→첫 응답 3.5초 | 19.3 tok/s (CPU 2스레드, `llama-server`), 실행→첫 응답 1.7초 |
| 최소 하드웨어·전제 | 로컬 추론형(현재 제품): x86-64 게스트, AVX2·FMA·F16C·BMI2 필요, virtio/NVMe만 지원·GPU 없음, 게스트 RAM은 모델 파일의 약 2배(7B는 9 GB 이상 실측)([하드웨어 티어](docs/hardware.md)). 게이트웨이형은 [기획서](docs/PLAN.md) B안(추론을 외부 GPU 노드/API로 위임)이라 로컬 모델 RAM은 필요 없지만 최소 사양 실측은 미확인 | x86-64 전용. 업스트림 실측 RAM 128 MB(Linux)·144 MB(Asterinas) — 모델을 올리지 않는 기준 | x86 베어메탈/QEMU, 자체 e1000 NIC 드라이버. 최소 RAM은 미확인 | 기존 OS가 먼저 필요. 최소 RAM·CPU 사양은 미확인 (Windows에서는 4 GB 미만 실행 파일만 실행 가능) | 기존 OS가 먼저 필요. 최소 사양은 미확인 | 기존 OS가 먼저 필요. 최소 사양 수치는 미확인 — 넓은 하드웨어 지원만 표방 |
| 라이선스 | 저장소에 LICENSE 파일 없음. [NOTICE](NOTICE): elixir_unikernel Apache-2.0, llama.cpp MIT, Asterinas MPL-2.0(커널 패치분도 같은 라이선스) | [Apache-2.0](https://github.com/bmalum/elixir_unikernel/blob/main/LICENSE); 번들 구성 요소는 각자 라이선스(NOTICE) | [MIT](https://github.com/local-llm-net/cllm/blob/main/LICENSE) | [Apache-2.0](https://github.com/mozilla-ai/llamafile/blob/main/LICENSE); llama.cpp 변경분은 MIT | [MIT](https://github.com/ollama/ollama/blob/main/LICENSE) | [MIT](https://github.com/ggml-org/llama.cpp/blob/master/LICENSE) |

실측 tok/s·크기·기동 시간은 모두 [성능 측정 문서](docs/perf-nucboxg3.md)의 NucBox G3 값(Qwen2.5-0.5B-Instruct Q4_K_M; 조건·편차는 해당 문서)이고, 이 표를 위해 재측정하지 않았다. elixir_unikernel은 추론이 없는 빌드 기반이라 이 기계 tok/s가 없고, '미확인'은 해당 프로젝트 README/문서와 위 측정 문서에 그 수치가 없는 경우다.

## 플랫폼 × 프로젝트 매트릭스

행은 CPU 아키텍처다. 커널·유니커널 계열(Asterinas, llm-os, elixir_unikernel, cllm)은 그 아키텍처의 네이티브 게스트로 도는지를, 호스트 실행형(llamafile, Ollama, llama.cpp)은 그 아키텍처 호스트 OS에서 도는지를 적는다. 문서에 에뮬레이션 실측이 있는 경우만 게스트 에뮬레이션으로 표기했다.

| | [Asterinas](https://github.com/asterinas/asterinas) | llm-os | [elixir_unikernel](https://github.com/bmalum/elixir_unikernel) | [cllm](https://github.com/local-llm-net/cllm) | [llamafile](https://github.com/mozilla-ai/llamafile) | [Ollama](https://github.com/ollama/ollama) | [llama.cpp](https://github.com/ggml-org/llama.cpp) |
|---|---|---|---|---|---|---|---|
| x86-64 | 동작 (Tier 1) | 동작 (게스트) | 동작 (게스트) | 동작 (x86 Multiboot) | 호스트 실행 (AMD64, AVX 필요) | 호스트 실행 (amd64 패키지) | 호스트 실행 |
| AArch64 (ARM64) | 동작 (Tier 2) | 게스트 에뮬레이션만 (네이티브 게스트 미지원) | 게스트 에뮬레이션만 (네이티브 미지원; Apple M 호스트에서 x86-64 TCG 실측 기록) | 미지원 (x86 전용) | 호스트 실행 (ARM64, ARMv8a 이상) | 호스트 실행 (arm64 패키지) | 호스트 실행 (Metal·arm64 빌드 등) |
| RISC-V 64 | 동작 (Tier 2) | 미지원 (x86-64 게스트 전용) | 미지원 (x86-64 전용 빌드) | 미지원 (x86 전용) | 미지원 (공식 지원 CPU 목록에 없음) | 미지원 (공식 패키지 없음) | 호스트 실행 (riscv64 빌드 경로; 최적화 문서는 SpacemiT SoC 전용) |
| LoongArch 64 | 동작 (Tier 3, 실험적) | 미지원 (x86-64 게스트 전용) | 미지원 (x86-64 전용 빌드) | 미지원 (x86 전용) | 미지원 (공식 지원 CPU 목록에 없음) | 미지원 (공식 패키지 없음) | 호스트 실행 (ggml-cpu에 loongarch64 아키텍처 분기) |

출처: Asterinas는 [업스트림 README의 Supported CPU Architectures 표](https://github.com/asterinas/asterinas#supported-cpu-architectures)(Tier 정의 포함), llm-os는 [하드웨어 티어](docs/hardware.md)(x86-64 게스트 전용, AArch64 게스트 포팅 필요 여부와 TCG 에뮬레이션 속도 한계), elixir_unikernel은 README 빌더의 x86-64 명시와 [limits 문서](https://github.com/bmalum/elixir_unikernel/blob/main/docs/book/src/reference/limits.md)(Apple M 호스트 TCG 측정, EC2는 x86-64만), cllm은 [아키텍처 개요](https://github.com/local-llm-net/cllm/blob/main/documentation/docs/architecture/overview.md)의 x86 Multiboot 표방, llamafile은 [공식 지원 문서](https://docs.mozilla.ai/llamafile/reference/support)의 Supported CPUs(AMD64·ARM64뿐), Ollama는 [Linux 설치 문서](https://docs.ollama.com/linux)의 amd64/arm64 패키지, llama.cpp는 [build 문서](https://github.com/ggml-org/llama.cpp/blob/master/docs/build.md)와 [riscv64 빌드 문서](https://github.com/ggml-org/llama.cpp/blob/master/docs/build-riscv64-spacemit.md) 및 ggml-cpu CMake의 riscv64/loongarch64 분기다. '미지원'은 공식 지원 목록·패키지·빌드 대상에 해당 아키텍처가 없는 경우로 적었고, 공식 문서로 판정할 근거가 없는 칸은 '미확인'으로 쓴다.

**llm-os 플랫폼 로드맵:** 오늘은 x86-64 게스트 전용이고, 다음 단계로 고른 seL4/Microkit + AtomVM 경로는 [M2 설계](docs/architecture-m2.md)가 고른 방향이나 현재 실증은 x86-64 QEMU까지뿐이라 아키텍처 중립 포팅이 검증된 것은 아니다.

## 성능

Intel N100 (NucBox G3), Qwen2.5-0.5B-Instruct Q4_K_M. 조건, 전체 표, 편차는 [docs/perf-nucboxg3.md](docs/perf-nucboxg3.md).

| VirtualBox VM, 2스레드 (5회 중앙값) | 이전 | v0.2.0 |
|---|---:|---:|
| 모델 로드 | 66.1초 | 11.1초 |
| `model_ready` (게스트 uptime) | 70.6초 | 15.3초 |

같은 호스트, 같은 질문 세트의 상대 속도 (기준 1.00x = llm-os VM 1스레드 v0.1.0, 클수록 빠름):

| 구성 | 생성 tok/s | 프롬프트 tok/s | 첫 토큰 (짧은 질문) | 기동 → 첫 응답 |
|---|---:|---:|---:|---:|
| llm-os VM 1스레드 (v0.1.0) | 11.4 (1.00x) | 24.7 (1.00x) | 1581 ms (1.00x) | 99.7초 (1.00x) |
| **llm-os VM 2스레드 (v0.2.0)** | 13.9 (1.22x) | 35.2 (1.43x) | 1036 ms (1.53x) | 38.4초 (2.60x) |
| llama.cpp CPU 2스레드 (Windows) | 19.3 (1.69x) | 50.6 (2.05x) | 604 ms (2.62x) | 1.7초 (60x) |
| llama.cpp CPU 4스레드 | 21.8 (1.91x) | 77.1 (3.12x) | 403 ms (3.92x) | 1.5초 (69x) |
| Ollama CPU 2스레드 | 19.1 (1.67x) | 48.8 (1.98x) | 639 ms (2.47x) | 3.5초 (29x) |
| Ollama 기본값 (CPU 4스레드) | 22.5 (1.97x) | 84.5 (3.42x) | 442 ms (3.58x) | 3.2초 (31x) |

llm-os의 기동 시간은 VM 전원부터(펌웨어, GRUB 5초 포함), llama.cpp·Ollama는 켜져 있는 Windows에서 프로세스 실행부터다. 2스레드 배수는 측정 회차에 따라 1.22x~1.36x였다.

## 비슷한 프로젝트

| | llm-os | [cllm](https://github.com/local-llm-net/cllm) | [llamafile](https://github.com/mozilla-ai/llamafile) |
|---|---|---|---|
| 핵심 구조 | Asterinas 커널 + 정적 `beam.smp` 하나(llama.cpp NIF) | x86 베어메탈 C Multiboot 유니커널([README](https://github.com/local-llm-net/cllm#readme)) | llama.cpp + Cosmopolitan Libc 단일 실행 파일([README](https://github.com/mozilla-ai/llamafile#readme)) |
| 덜어낸 것 | 리눅스 커널, 셸, 패키지 관리자 | OS, 컨테이너, 사용자 공간([README](https://github.com/local-llm-net/cllm#readme)) | 설치 과정. 기존 OS 위에서 실행([README](https://github.com/mozilla-ai/llamafile#readme)) |
| 부팅부터 첫 응답까지 | 38.4초 (VM 전원부터) | - (`/health`까지 22.0초, 채팅 응답 없음) | 1.9초 (부팅 제외, 켜진 Windows에서 실행부터) |
| 생성 tok/s | 13.9 (VM, 2스레드) | - (추론 미구현) | 16.5 (Windows, 2스레드) |
| 이미지 크기 (모델 제외) | 부팅 ISO 27.0 MB | 커널 56,820 B | 실행 파일 367 MB |
| 라이선스 | - (저장소에 LICENSE 파일 없음) | [MIT](https://github.com/local-llm-net/cllm/blob/main/LICENSE) | [Apache-2.0](https://github.com/mozilla-ai/llamafile/blob/main/LICENSE) (llama.cpp 변경분은 MIT) |

수치는 모두 위의 NucBox G3에서 직접 잰 값이다. cllm은 `main`이 그대로는 빌드되지 않아 README에 적힌 include 한 줄을 넣어 빌드했다([자세히](docs/perf-nucboxg3.md#cllm-where-it-stops)).

관련 프로젝트(측정하지 않음):

- [Unikernel.ai](https://www.unikernel.ai/): AI 에이전트용 마이크로VM·유니커널 런타임.
- [llm.asm](https://github.com/alesha-pro/llm.asm): UEFI에서 바로 부팅하는 어셈블리 베어메탈 LLM 추론 실험(개념증명).

## 빨리 돌려 보기

x86-64 리눅스 호스트, Docker(buildx), `/dev/kvm` 쓰기 권한이 필요하다. 호스트에 QEMU가 없으면 컨테이너로 띄운다.

```sh
git clone --recurse-submodules <이 저장소> && cd llm-os
make all                        # 이미지 + 커널 2종. 처음 약 20분
make model model-volume         # Qwen2.5-0.5B (398 MB) -> build/model.raw
make run                        # Asterinas로 부팅, http://127.0.0.1:18080 (Ctrl-a x 로 종료)

make model-7b model-volume-7b   # Qwen2.5-7B (4.7 GB) -> build/model-7b.raw
make run-7b                     # 게스트 10 GB, 6 vCPU
```

```sh
curl -s http://127.0.0.1:18080/v1/chat/completions -H 'content-type: application/json' \
  -d '{"messages":[{"role":"user","content":"안녕?"}],"stream":true}'
python3 scripts/chat-test.py http://127.0.0.1:18080     # 3턴 대화 테스트
```

## 구조

| 경로 | 내용 |
|---|---|
| `upstream/elixir_unikernel` | 업스트림 서브모듈(수정 없음). OTP·Elixir 정적 빌드, Asterinas 패치, `/init` |
| `native/llmos_nif` | Rust NIF(rustler). candle 백엔드와 llama.cpp 백엔드 |
| `native/llama_shim` | llama.cpp C API를 감싼 얇은 C++ 계층 |
| `app` | Elixir 앱: `LlmOs.Engine`(모델·요청 큐), `LlmOs.Router`(OpenAI 호환 API), 채팅 페이지 |
| `builder`, `scripts` | Docker 빌드 단계, 빌드·부팅·테스트 스크립트 |
| `models/SHA256SUMS` | 모델 체크섬. 가중치는 저장소에 없고 `scripts/fetch-model.sh`가 받는다 |

라이선스와 출처 표기는 [NOTICE](NOTICE).
