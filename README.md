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
