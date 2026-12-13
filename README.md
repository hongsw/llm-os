# llm-os

Windows / VirtualBox 7.2 small-model validation: see [docs/virtualbox.md](docs/virtualbox.md).

전원을 넣으면 곧바로 LLM을 서빙하는 머신 이미지. [elixir_unikernel](https://github.com/bmalum/elixir_unikernel) 기반: Asterinas 커널(Rust) + 정적 링크된 `beam.smp` 하나. 셸도 패키지 관리자도 없고, 추론 엔진(llama.cpp, candle)은 Rust NIF로 `beam.smp` 안에 들어 있다.

현재 상태(2026-12-13): 1단계 타당성 게이트 4개 통과. Qwen2.5-7B-Instruct(Q4_K_M)를 KVM 게스트에서 CPU로 서빙한다. 생성 7~9 tok/s, 부팅 후 68초에 준비, 게스트 메모리 9 GB 이상.

- 기획서와 1단계 결과: [docs/PLAN.md](docs/PLAN.md)
- 게이트별 기록(실측값, 재현 명령): [1 부팅](docs/gates/gate1-upstream-boot.md) · [2 정적 NIF](docs/gates/gate2-static-nif.md) · [3 추론](docs/gates/gate3-inference.md) · [4 서빙 + 채팅](docs/gates/gate4-serving-chat.md)
- 하드웨어 티어: [docs/hardware.md](docs/hardware.md)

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
