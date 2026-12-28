# llm-os

[English](README.md) | 한국어

> 이 문서는 2026-12-18까지의 한국어 README를 보존한 것이다(아래 "첫 화면"만 2026-12-26에 새로 찍었다). 최신 내용은 [영어 README](README.md)를 본다.

**최신 버전: [v0.2.0](https://github.com/hongsw/llm-os/releases/tag/v0.2.0)** — 부팅 ISO·커널·initramfs를 릴리즈에서 받을 수 있다(모델 파일은 별도). VirtualBox의 2스레드 멈춤을 고쳐 **2스레드가 기본값**이고, 모델 로드가 66.1초에서 11.1초로 줄었다.

Windows / VirtualBox 7.2 small-model validation: see [docs/virtualbox.md](docs/virtualbox.md).

전원을 넣으면 곧바로 LLM을 서빙하는 머신 이미지. [elixir_unikernel](https://github.com/bmalum/elixir_unikernel) 기반: Asterinas 커널(Rust) + 정적 링크된 `beam.smp` 하나. 셸도 패키지 관리자도 없고, 추론 엔진(llama.cpp, candle)은 Rust NIF로 `beam.smp` 안에 들어 있다.

현재 상태(2026-12-13): 1단계 타당성 게이트 4개 통과. Qwen2.5-7B-Instruct(Q4_K_M)를 KVM 게스트에서 CPU로 서빙한다. 생성 7~9 tok/s, 부팅 후 68초에 준비, 게스트 메모리 9 GB 이상.

## 첫 화면

첫 부팅에 한국어와 영어 중 하나를 고른다. 데이터 디스크가 있으면 저장하고, 없으면 부팅마다 묻는다. 첫 화면에서 L을 누르면 다시 고른다. 채팅에서 쓰는 말이 바뀌면 화면도 따라 바뀐다.

<p align="center"><a href="docs/images/first-1-boot-logo.png"><img src="docs/images/first-1-boot-logo.png" width="100%" alt="부팅 화면: 글자로 그린 llm-os 로고, 'boot straight into an LLM' 문구, 버전 v0.4.0-dev, init 로그 네 줄"></a><br>
<sub><b>1. 부팅.</b> 로고와 기계가 시작하는 것들이 나온다.</sub></p>

<p align="center"><a href="docs/images/first-2-language.png"><img src="docs/images/first-2-language.png" width="100%" alt="언어 화면: 큰 글씨의 선택지 둘, 1 한국어와 2 English"></a><br>
<sub><b>2. 언어.</b> 첫 부팅에 한 번 묻는다. 화살표와 Enter, 또는 1과 2로 고른다.</sub></p>

<p align="center"><a href="docs/images/first-3-screen-en.png"><img src="docs/images/first-3-screen-en.png" width="100%" alt="영어 첫 화면: 'Who should answer?', 선택지는 Model on this machine과 External API (gateway)"></a><br>
<sub><b>3. 첫 화면, 영어.</b> 다음 부팅부터는 여기서 시작한다. 이 기계의 모델과 외부 API 중 누가 답할지 고른다.</sub></p>

<p align="center"><a href="docs/images/first-3-screen-ko.png"><img src="docs/images/first-3-screen-ko.png" width="100%" alt="한국어 첫 화면: '누가 답할까요?', 선택지는 이 기계의 모델과 외부 API (게이트웨이)"></a><br>
<sub><b>3. 첫 화면, 한국어.</b> 한국어를 골랐을 때의 같은 화면이다.</sub></p>

<p align="center"><a href="docs/images/first-4-time-zone-en.png"><img src="docs/images/first-4-time-zone-en.png" width="100%" alt="영어 시간대 화면: 'Where are you?', 검색 칸, UTC 오프셋과 현지 시각이 붙은 지역 목록"></a><br>
<sub><b>4. 시간대, 영어.</b> 첫 부팅에 한 번 묻는다. 목록에서 고르거나 나라, 도시, 오프셋을 입력한다.</sub></p>

<p align="center"><a href="docs/images/first-4-time-zone-ko.png"><img src="docs/images/first-4-time-zone-ko.png" width="100%" alt="한국어 시간대 화면: '어디에 계세요?', 검색 칸에 서울을 입력해 Asia/Seoul, UTC+09:00 하나가 나온 모습"></a><br>
<sub><b>4. 시간대, 한국어.</b> 서울을 입력하면 바로 찾는다. 첫 화면에서 T를 누르면 다시 고를 수 있다.</sub></p>

<p align="center"><a href="docs/images/first-5-chat-en.png"><img src="docs/images/first-5-chat-en.png" width="100%" alt="영어 채팅: 'What is the capital of France?'라는 질문과 모델의 답, 위쪽 줄에 현지 시각과 Asia/Seoul"></a><br>
<sub><b>5. 대화, 영어.</b> 영어로 물으면 답과 화면 글자가 영어로 나온다.</sub></p>

<p align="center"><a href="docs/images/first-5-chat-ko.png"><img src="docs/images/first-5-chat-ko.png" width="100%" alt="한국어 채팅: '안녕하세요'라는 말과 모델의 한국어 답, 화면 글자도 한국어"></a><br>
<sub><b>5. 대화, 한국어.</b> 한국어를 고르면 한글 입력이 처음부터 켜져 있다. Shift+Space로 한/영을 바꾼다.</sub></p>

<sub>언어 화면을 넣은 main을 QEMU에서 부팅해 찍은 화면, 2026-12-26, 내장 Qwen2.5-0.5B. 800x600 화면을 두 배로 키웠고 그 밖에는 고치지 않았다. 네트워크 카드 없이 부팅했다. 다시 찍기: [`scripts/readme-screens.py`](scripts/readme-screens.py).</sub>

## Microkit AtomVM 프로세스 복구 실증

x86-64 seL4/Microkit QEMU에서 하나의 AtomVM `GlobalContext`를 부팅해, 커스텀 Erlang supervisor(PID 1)가 자식 PID 2의 `req-1` 응답 뒤 의도적 종료의 `DOWN`을 받고 자식 PID 3으로 교체해 `req-2` 응답을 받는 것을 확인했다. Gleam `respond(String) -> String`은 각 요청에 `reply:` 접두 응답을 만들며, 실제 시리얼에는 [`DOWN`과 새 PID](microkit/atomvm/evidence/serial-actual-2026-12-14.log#L88-L91) 및 [서비스·supervisor 소스](microkit/atomvm/gleam/src/service.gleam)와 [재현 명령](microkit/atomvm/README.md)이 있다.

이 실증은 요청 사이 자식 종료 뒤 교체만 다룬다. 진행 중 요청의 재시도, 상태 보존, LLM 장애 복구, 복구 지연, 또는 추론 성능 향상을 검증한 결과는 아니다.

- 기획서와 1단계 결과: [docs/PLAN.md](docs/PLAN.md)
- 게이트별 기록(실측값, 재현 명령): [1 부팅](docs/gates/gate1-upstream-boot.md) · [2 정적 NIF](docs/gates/gate2-static-nif.md) · [3 추론](docs/gates/gate3-inference.md) · [4 서빙 + 채팅](docs/gates/gate4-serving-chat.md) · [5 게이트웨이](docs/gates/gate5-gateway.md) · [실험 1 음성 왕복](docs/gates/exp1-voice-roundtrip.md)
- 레이어 개념(MCP·도구 호출·KV 캐시가 OS의 어디인지, 최적화 후보): [docs/LAYERS.md](docs/LAYERS.md)
- 하드웨어 티어: [docs/hardware.md](docs/hardware.md)
- 평가 기준(음성·화면·OS 운영): [docs/EVAL.md](docs/EVAL.md) · 근거 조사: [docs/research](docs/research/conversational-os-evaluation.md)
- 대화 언어는 사람이 하는 말을 따른다(UXUI-AI 원칙, 브라우저 로캘·언어 메뉴 아님): [docs/UX.md](docs/UX.md#한국어)
- 에이전트 수준 A0–A5(위임 범위, 일정·생활정보·예약 과제 평가): [docs/AGENT-LEVELS.md](docs/AGENT-LEVELS.md) · [English](docs/AGENT-LEVELS.en.md)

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
| 라이선스 | [Apache-2.0](LICENSE) (자세한 출처는 [NOTICE](NOTICE)) | [MIT](https://github.com/local-llm-net/cllm/blob/main/LICENSE) | [Apache-2.0](https://github.com/mozilla-ai/llamafile/blob/main/LICENSE) (llama.cpp 변경분은 MIT) |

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
API_KEY=my-key make run         # Asterinas로 부팅, http://127.0.0.1:18080 (Ctrl-a x 로 종료)

make model-7b model-volume-7b   # Qwen2.5-7B (4.7 GB) -> build/model-7b.raw
make run-7b                     # 게스트 10 GB, 6 vCPU
```

```sh
curl -s http://127.0.0.1:18080/v1/chat/completions -H 'authorization: Bearer my-key' -H 'content-type: application/json' \
  -d '{"messages":[{"role":"user","content":"안녕?"}],"stream":true}'
python3 scripts/chat-test.py http://127.0.0.1:18080     # 3턴 대화 테스트. 키를 보내지 않으므로 기계를 NO_KEY=1 make run 으로 띄운다
```

네트워크 API는 키를 묻는다. 키를 받지 못한 기계는 스스로 만들어 자기 화면에 보여 준다([first-boot-key](docs/first-boot-key.ko.md)). `make run`에는 화면이 없으므로 `API_KEY=`로 주거나 `NO_KEY=1`로 연다.

### 게이트웨이 모드

같은 이미지와 API로, 내장 추론 대신 OpenAI 호환 서버(Ollama, vLLM, 외부 API)에 넘긴다. 모델 볼륨이 필요 없고, KVM에서 시작 후 첫 토큰까지 2.80초(중앙값)다. 설정과 업스트림 키 전달 방법은 [게이트 5](docs/gates/gate5-gateway.md).

```sh
API_KEY=my-key MODEL_IMG= MEM=1G scripts/run.sh llmos.upstream=http://10.0.2.2:11434/v1 llmos.upstream_model=llama3:latest
```

## 구조

| 경로 | 내용 |
|---|---|
| `upstream/elixir_unikernel` | 업스트림 서브모듈(수정 없음). OTP·Elixir 정적 빌드, Asterinas 패치, `/init` |
| `native/llmos_nif` | Rust NIF(rustler). candle 백엔드와 llama.cpp 백엔드 |
| `native/llama_shim` | llama.cpp C API를 감싼 얇은 C++ 계층 |
| `app` | Elixir 앱: `LlmOs.Engine`(모델·요청 큐), `LlmOs.Router`(OpenAI 호환 API), `LlmOs.Gateway`(업스트림 프록시), 채팅 페이지 |
| `builder`, `scripts` | Docker 빌드 단계, 빌드·부팅·테스트 스크립트 |
| `examples/apps` | 앱 확장 지점의 예제 앱. llm-os 위에서 도는 앱의 계약은 [docs/apps/README.md](docs/apps/README.md) |
| `models/SHA256SUMS` | 모델 체크섬. 가중치는 저장소에 없고 `scripts/fetch-model.sh`가 받는다 |

llm-os 자체 코드는 [Apache-2.0](LICENSE) 라이선스이며, 구성 요소별 라이선스와 출처 표기는 [NOTICE](NOTICE)를 본다. 버전·출처·배포 의무(GPL/LGPL/MPL 소스 제공, llm-os 위에서 도는 앱의 라이선스 경계)는 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)에 있다.
