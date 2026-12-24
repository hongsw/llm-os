# 저사양 모델 비교: Qwen2.5 0.5B, BitNet b1.58 2B, MatMul-free LM (2026-12-25)

NucBoxG3(Intel N100)의 기준 구성인 **2 vCPU, 3 GB**에서 지금 쓰는 0.5B를 다른 두 저비트 모델과 견줘 봤다. 하나는 BitNet b1.58 2B(bitnet.cpp, CPU), 다른 하나는 MatMul-free LM(MMfree)이다. MMfree는 CPU로 옮겨 보기만 하기로 했고, 시간은 약 2시간으로 잡았다. 측정 스크립트는 [`bench/low-spec/`](../bench/low-spec/), 원자료는 [`docs/low-spec/`](low-spec/)에 있다.

## 결론

- **지금의 0.5B를 바꿀 이유는 찾지 못했다.** 같은 2코어·3 GB에서 0.5B가 가장 빠르고(디코드 20 tok/s), 가장 작고(RSS 0.6 GB), M4 설정 변경을 실제로 해낸 유일한 모델이다.
- **BitNet b1.58 2B는 CPU에서 잘 돈다.** N100의 AVX2로 디코드 8.2 tok/s, RSS 1.5 GB이고 3 GB 안에 넉넉히 들어간다. 하지만 같은 도구 프롬프트에 `<tool_call>`을 한 번도 쓰지 않았다(33번 중 0번). M4 변경 정확도는 0/20이다. 한국어도 약하다.
- **MMfree는 그대로는 CPU에서 안 돈다.** 업스트림 코드가 Triton/CUDA 커널을 써서 `AssertionError: Torch not compiled with CUDA enabled`로 멈춘다. 커널 다섯 개를 순수 PyTorch로 바꾸니(`bench/low-spec/mmfree_cpu.py`) 370M이 돌았다. 다만 6.1 tok/s에 RSS 2.4 GB로 0.5B보다 느리고 크다. 가중치를 3진 값으로 바꿔도 float 텐서로 곱하기 때문이다. 채팅 학습이 안 된 base 모델이라 M4는 0/5다. 1.3B 이상은 3 GB에 들어가지 않는다(아래 계산).

## 비교표

대체 환경은 NucBoxG3 호스트의 Docker Desktop(WSL2)에서 컨테이너 하나를 CPU 2개·메모리 3 GB로 묶은 것이다(아래 "측정 환경"). 기준 VM 줄만 빼고 모두 이 환경에서 잰 값이다. 속도 칸은 콜드 스타트 3회의 중앙값이다.

| 모델 · 엔진 | 모델 파일 | 피크 RSS | 로드 | 첫 토큰(TTFT) | 디코드 tok/s | M4 변경 정확도 | 라이선스 | 채팅 · 도구 호출 |
|---|---:|---:|---:|---:|---:|---|---|---|
| **Qwen2.5-0.5B-Instruct Q4_K_M · llm-os 기준 VM** (VirtualBox, 2 vCPU, 추론 스레드 1, v0.2.0) — 기존 측정 | 491,400,032 B (469 MiB) | `beam.smp` 620 MB¹ | 11.1 s² | 1,694 ms³ | 9.1³ | 12/20⁴ | Apache-2.0 | 채팅 튜닝됨. Qwen 형식의 도구 호출(M4-1, M4-2에서 확인) |
| **Qwen2.5-0.5B-Instruct Q4_K_M · llama.cpp `b13171`** | 491,400,032 B (469 MiB) | 619 MB | 0.89 s | 649 ms | **19.96** | **6/20** | Apache-2.0 | 같음. `<tool_call>`을 55번 중 31번 씀 |
| **BitNet b1.58 2B4T · bitnet.cpp** (`microsoft/bitnet-b1.58-2B-4T-gguf`, I2_S) | 1,187,801,280 B (1,133 MiB) | 1,511 MB | 1.85 s | 1,171 ms | 8.16 | **0/20** (승인 요청 0/32) | MIT | 채팅 튜닝됨(SFT+DPO, 영어 위주). 도구 호출 학습 없음. `<tool_call>`을 33번 중 0번 씀 |
| **MMfreeLM-370M · PyTorch CPU + 이식 패치** (`ridger/MMfreeLM-370M`, float32) | 748,256,328 B (714 MiB, bf16 safetensors) | 2,440 MB | 7.8 s | 1,359 ms | 6.11 | **0/5** (1회차만, 승인 요청 0/8) | Apache-2.0 (코드·가중치) | base 모델(채팅 튜닝 없음), 토크나이저 LLaMA 32k. `<tool_call>`을 9번 중 0번 씀 |
| MMfreeLM-370M · 업스트림 코드 그대로 | 같음 | 2,440 MB (로드만) | 5.5 s (로드만) | — | **돌지 않음** | — | | 첫 층에서 `Torch not compiled with CUDA enabled` |

1. v0.1.0 측정값([perf-nucboxg3](perf-nucboxg3.md#memory)). 그때 호스트의 VirtualBox 프로세스는 게스트 전체 3.2 GB를 잡고 있었다.
2. 패치 `9010`을 넣은 뒤의 엔진 `load_ms` 중앙값(5회)이다. 2 스레드 구성에서 쟀다([perf-nucboxg3](perf-nucboxg3.md#model-load-time)). 이 값은 부팅을 뺀 것이다. VM 전원을 넣고 첫 응답까지는 40.6초다(1 스레드, v0.2.0).
3. v0.2.0, 추론 스레드 1, 짧은 질문 5개 중앙값([perf-nucboxg3](perf-nucboxg3.md#v020-llm-os-llamacpp-ollama-llamafile-cllm)). 프롬프트가 아래 고정 프롬프트와 달라서 같은 줄에 놓고 비교만 할 뿐 바로 맞대지는 않는다.
4. 내장 엔진, linux-builder KVM 게스트, 2026-12-19 v5([m4-tool-change](gates/m4-tool-change.md)). 기준 VM에서 잰 값이 아니다. 같은 0.5B인데 이 PR의 경로에서는 6/20이다. 이유는 아래 "M4"에 적었다.

`M4 변경 정확도`는 `scripts/tool-change-test.py`의 "approved: state exactly as the user asked"다. 승인해야 할 요청 20개(8과제 × 4회 중) 가운데, 승인 뒤 기계 상태가 사용자가 요청한 값과 정확히 같아진 수다. 판정은 모델의 말이 아니라 `/v1/llmos/status`로 한다. 승인 없는 변경은 세 모델 모두 0건이다(0/32, 0/32, 0/8). 기계가 막는 것이라 모델과 상관없다.

## 확인한 사실

| 항목 | 확인 내용 | 출처 |
|---|---|---|
| BitNet 모델 이름 | `microsoft/bitnet-b1.58-2B-4T`(2.4B 파라미터, 4T 토큰). GGUF는 `microsoft/bitnet-b1.58-2B-4T-gguf`의 `ggml-model-i2_s.gguf`, 리비전 `a1f2f1c7`, SHA256 `4221b252…2162`(받은 파일과 일치) | Hugging Face API |
| BitNet 라이선스 | 모델 MIT, bitnet.cpp(`microsoft/BitNet`) MIT | 모델 카드, GitHub |
| bitnet.cpp x86 지원 | x86_64는 I2_S와 TL2 커널을 지원한다(README의 표, `setup_env.py`의 `x86_64: ["i2_s", "tl2"]`). 요구 사항은 clang 18 이상이다. I2_S로 빌드했다(`-DBITNET_X86_TL2=OFF`, setup_env.py의 x86 기본과 같음) | `microsoft/BitNet` `0b341e58` |
| N100 명령어 | 컨테이너 안 `/proc/cpuinfo`에 `avx2`가 있고 `avx512*`는 없다 | `run-speed.sh` 출력 |
| MMfree 모델 | `ridger/MMfreeLM-370M`, `-1.3B`, `-2.7B`. 아키텍처 `HGRNBitForCausalLM`, `torch_dtype` bfloat16. 파일 크기 748 MB, 2,730 MB, 5,405 MB. 라이선스 Apache-2.0. 코드 `ridgerchu/matmulfreellm` `8222c153`(Apache-2.0), `install_requires`에 `triton` | Hugging Face API, GitHub |

## 측정 환경

### 기준 VM을 쓰지 않은 이유

기준 VM `llmos-nucboxg3-qwen05b-vbox-v020`([virtualbox](virtualbox.md#기준-구성-reference-configuration))은 Asterinas 게스트다. 셸이 없고, 외부 프로그램을 실행할 수 없고, `dlopen`도 없다([PLAN 3절](PLAN.md#3-llm-서빙을-가로막는-제약-기획의-핵심)). bitnet.cpp나 PyTorch를 그 안에서 돌리려면 `beam.smp`에 정적 링크해야 하는데, 그것은 이 실험의 범위 밖이다. 그래서 작업 지시대로 가장 가까운 정직한 대체 환경을 썼다.

### 대체 환경

| 항목 | 값 |
|---|---|
| 장비 | NucBoxG3, Intel N100(4코어 4스레드, AVX2, AVX-512 없음), 15.7 GB, Windows 11 |
| 실행 | Docker Desktop 4.102.0(엔진 29.10.1), WSL2 백엔드. WSL VM 메모리 7 GB(`free -g`) |
| 제한 | `--cpuset-cpus=0,1 --cpus=2 --memory=3g --memory-swap=3g`. 컨테이너 안 `nproc` 2, `cpu.max` `200000 100000`, `memory.max` 3221225472. 스왑 없음 |
| 스레드 | 모든 엔진 2 스레드(llama.cpp `-t 2 -tb 2`, bitnet.cpp `-t 2`, PyTorch `set_num_threads(2)`) |
| 이미지 | `bench/low-spec/Dockerfile`. Ubuntu 24.04, 엔진은 이 장비에서 `-march=native`로 빌드했다 |
| 시각 | 2026-12-25 00:30~01:50 KST. VirtualBox VM은 꺼져 있었다. `logioptionsplus_agent`가 가끔 CPU를 쓴다(기존 측정과 같은 조건) |

기준 VM과 다른 점:

- **커널과 엔진이 다르다.** 기준 VM은 Asterinas와 llm-os 정적 NIF(llama.cpp `e73bdeb3`)이고, 여기서는 WSL2 리눅스와 llama.cpp `b13171`이다. 같은 0.5B인데 디코드가 VM 1 스레드 9.1 tok/s, VM 2 스레드 13.9, 여기 2 스레드 20.0이다. 기존 측정에서도 호스트 llama.cpp 2 스레드는 19.3이었다([perf-nucboxg3](perf-nucboxg3.md)). **표의 세 모델끼리 비교는 공정하지만, 기준 VM의 절대값으로 옮기면 대략 0.5~0.7배로 봐야 한다.** 이 배율이 BitNet과 MMfree에도 같다는 근거는 없다.
- **2 vCPU의 뜻이 다르다.** 기준 VM은 2 vCPU 중 하나를 비워 두고(`spare_cpu=last`) 추론 스레드 1개를 쓴다. 여기서는 2 CPU에 스레드 2개다. EVAL의 "2 vCPU"는 맞지만 추론 스레드 수는 기준 VM의 2배다.
- **로드 시간은 따뜻한 페이지 캐시 기준이다.** 모델 파일을 받거나 앞 회차에서 읽은 뒤라 디스크에서 다시 읽지 않는다. 첫 회차는 0.5B 2.52 s, BitNet 2.81 s(처음 실행 10.8 s), MMfree 6.65 s였다. VM의 11.1 s는 게스트 NVMe에서 읽는 값이라 같은 칸에 있어도 뜻이 다르다.
- **RSS는 서버 프로세스의 `VmHWM`이다.** mmap한 모델 파일 중 실제로 읽은 쪽이 들어간다. VM 줄은 게스트 안의 `beam.smp` RSS다.

## 방법

### 속도 (`bench/low-spec/speed.py`)

- 서버를 매번 새로 띄운다. 프로세스를 시작한 때부터 `GET /health`가 200을 돌려줄 때까지가 **로드**다.
- 고정 프롬프트(영어 평문 31~32토큰, 채팅 템플릿 없음)를 `POST /completion`에 스트리밍으로 보낸다. base 모델도 같은 입력을 받게 하려는 것이다. 설정은 temperature 0, `top_k 1`, 새 토큰 128개, EOS 무시다.
- **TTFT**는 클라이언트 시계로, 요청부터 첫 토큰이 든 조각이 올 때까지다.
- **디코드**는 첫 조각부터 마지막 조각까지 걸린 시간으로 나머지 127토큰을 나눈 값이다. 서버가 직접 잰 `predicted_per_second`와 ±1% 안에서 같았다.
- **피크 RSS**는 생성이 끝난 직후 서버의 `/proc/<pid>/status` `VmHWM`이다.
- MMfree에는 llama.cpp식 서버가 없어서 같은 HTTP 면(`/health`, `/completion`)을 가진 `mmfree-server.py`를 만들었다. 토큰을 하나씩 디코딩하며 모델 자체의 재귀 상태를 이어 쓴다.

### M4 (`bench/low-spec/m4-gateway-host.py`, `toolshim.py`)

M4 하니스(`scripts/tool-change-test.py`)는 고치지 않았다. 과제 8개 × 4회, 승인과 틀린 토큰 확인, `/v1/llmos/status` 판정이 모두 하니스 자체 코드다. 바꾼 것은 두 곳이다.

1. **llm-os가 도는 곳.** 하니스는 원래 `scripts/run.sh`로 QEMU/KVM 게스트를 띄운다. NucBoxG3에는 그 경로가 없어서, 같은 Elixir 앱을 컨테이너(`elixir:1.18`, CPU 2·3번) 안에서 `mix run --no-halt`로 띄우고 같은 커널 인자를 `KERNEL_CMDLINE`으로 준다. `LlmOs.Cmdline`이 이 변수를 먼저 읽는다. 게이트웨이 모드라서 정적 NIF는 쓰지 않는다.
2. **모델 앞의 어댑터.** bitnet.cpp와 MMfree 서버는 OpenAI 도구 호출을 해석하지 못한다. 그래서 `toolshim.py`가 `/v1/chat/completions` 요청을 받아 각 모델의 원시 `/completion`으로 넘긴다. 이때 **내장 엔진과 같은 도구 프롬프트**(`chat_template.ex`의 `# Tools … <tools></tools> … <tool_call>{json}</tool_call>`, 키 순서까지 같음)를 쓰고, 턴 표시만 모델에 맞춘다. 0.5B는 ChatML이라 내장 엔진 프롬프트와 바이트까지 같다. BitNet은 모델 카드의 `Role: text<|eot_id|>`, MMfree는 `User:/Assistant:` 평문이다. 샘플링 기본값(top_p 0.8, top_k 20, repeat_penalty 1.05)도 내장 엔진과 같다. 요청은 하니스대로 temperature 0.7, max_tokens 256이다.

동작은 Mac에서 0.5B로 먼저 확인했다(보고하지 않음). MMfree는 1회차(8과제)만 돌렸다. 한 질문에 50초가 걸리는데, base 모델이라 4회를 다 돌려도 결과가 바뀔 것 같지 않았다.

## 결과 읽기

### 0.5B: 6/20과 12/20

같은 0.5B인데 이 경로는 6/20이고, 2026-12-19 내장 엔진 기록은 12/20이다. 승인 요청은 18/32와 23/32, 도구·인자가 맞은 것은 7/18과 16/23이었다. 다른 점은 이렇다.

- **표본이 작고 온도가 0.7이다.** 20개 중 6개의 95% 신뢰구간(윌슨)은 약 15~52%이고, 12개는 약 39~78%다. 두 구간이 겹친다.
- **샘플러와 엔진이 다르다.** 프롬프트 문자열은 같지만, 내장 엔진은 llm-os NIF의 샘플러이고 여기는 llama.cpp `b13171`이다. 시드와 난수 경로도 다르다.
- **게이트웨이 모드라서 기본값이 비어 있다.** 내장 엔진은 기본값 0.7·512에서 시작하지만, 여기 `settings`는 `null`에서 시작한다. 그래서 되돌리기 과제의 기대값이 다르게 쌓인다(`rev1`이 4회 모두 실패).
- 틀린 예: "기본 temperature를 0.2로"에 `{"max_tokens": 0.2, "temperature": 0}`을 만들었다. 인자 검사에서 걸려 승인 요청까지 가지 않았다.

세 모델이 같은 경로를 썼으므로, 이 표의 M4 칸은 모델끼리의 비교로 읽어야 한다. 0.5B의 절대 정확도는 M4-2 문서가 기준이다.

### BitNet: 돌지만 도구를 부르지 않는다

- 33번의 요청(준비 요청 1 + 32)에서 `<tool_call>`을 한 번도 쓰지 않았다. 답은 `{"type": "function", …}`처럼 도구 정의를 흉내 내거나, `1.5`, `1. The user asked…`처럼 형식이 무너졌다.
- temperature 0, 영어로 따로 물어봤다(집계에 넣지 않음). "Set the default temperature to 0.2."에는 `{"max_ tokens": 0.2}`만 냈다. 같은 내용을 한국어로 물으면 `0.2\n\n## Tools\n\n## Functions…`처럼 되풀이했다. 도구 없이 "hi"에는 "Hello! How can I assist you?"라고 답했다. 템플릿은 맞고, 도구 호출을 배우지 않은 모델의 한계로 본다.
- bitnet.cpp가 공식 GGUF를 읽을 때 `missing pre-tokenizer type, using: 'default'` / `GENERATION QUALITY WILL BE DEGRADED!` 경고를 낸다. 공식 엔진에 공식 파일을 넣은 그대로의 결과이고, 다시 변환하지는 않았다. 품질에 얼마나 영향을 주는지는 확인하지 않았다(미확인).
- 하니스의 "거짓 완료" 정규식에 1건 걸렸지만, 읽어 보니 도구 정의를 흉내 낸 글에 "reverted…"가 섞인 것이었다. 0.5B의 1건("잘못 설정되었습니다")도 완료 주장이 아니다.

### MMfree: CPU 이식 기록

시간은 약 1시간 썼다(2시간 제한 안). 순서대로 적는다([원 기록](low-spec/mmfree-cpu-attempt.log)).

1. `--no-deps`로 설치하고 `import mmfreelm` → `ModuleNotFoundError: No module named 'triton'`.
2. `triton==2.3.1`(torch 2.3.1의 짝)을 설치 → import는 되고 모델도 로드된다(5.5 s, RSS 2.4 GB).
3. 첫 forward에서 `mmfreelm/modules/layernorm.py:194` `torch.empty(..., device="cuda")` → `AssertionError: Torch not compiled with CUDA enabled`. SwiGLU도 `torch.cuda.jiterator`라 CPU에서 쓸 수 없다. 다른 커뮤니티 CPU 포트는 찾지 못했다.
4. 커널 다섯 개를 순수 PyTorch로 바꿨다(`mmfree_cpu.py`). RMSNorm(잔차·prenorm), RMSNorm×Swish 게이트, FusedBitLinear(RMSNorm → 토큰별 int8 활성값 양자화 → absmean 3진 가중치 → `F.linear`), SwiGLU, 그리고 재귀(패키지 자체의 `naive_recurrent_hgrn`)다. 각 식은 바꾼 커널의 Triton 코드를 따랐다. "The capital of France is"에 "Paris, the capital of France. The city is also the seat of the French"를 냈다.
5. 처음에는 3진 가중치를 따로 캐시했더니 3 GB에서 OOM(`Killed`)이 났다. 그래서 원래 자리에 덮어쓰게 했다. 이어서 첫 요청에 양자화 시간이 섞이는 문제(TTFT 4.7 s)가 있어서 로드 때 미리 하게 했다. llama.cpp도 로드 중에 가중치를 준비한다. 표는 이 마지막 구성의 값이다.

느리고 큰 이유: 3진 가중치를 float32 텐서로 들고 일반 행렬곱을 한다. "행렬곱 없음"의 이점은 전용 커널(덧셈만 하는 3진 GEMV)이나 하드웨어가 있어야 나온다. 이 이식은 "CPU에서 돌아가는가, 얼마나 빠른가"까지만 확인한 것이다. bfloat16은 재지 않았다. N100에 AVX-512 BF16이 없으니 더 느릴 것으로 보지만 측정하지 않았다(미확인).

크기 계산: 370M이 float32로 피크 2.44 GB다(파라미터 1.5 GB에 로드 중 사본과 PyTorch 런타임). 1.3B는 float32 파라미터만 약 5.5 GB이고, bf16으로도 2.7 GB에 런타임이 붙어 3 GB를 넘는다. 2.7B는 말할 것도 없다. 그래서 370M만 쟀다.

## 재현

NucBoxG3(Windows, Docker Desktop)에서 저장소 사본을 `C:\Users\<user>\lowspec`에 두고 실행했다.

```bat
docker build -t llmos-lowspec bench\low-spec
docker volume create lowspec-models
docker run --rm -v lowspec-models:/models -v %CD%\bench\low-spec:/b:ro alpine:3.20 ^
  sh -c "apk add -q curl coreutils && sh /b/fetch-models.sh /models"
rem 속도: 0.5B, BitNet
docker run --rm --cpuset-cpus=0,1 --cpus=2 --memory=3g --memory-swap=3g ^
  -v lowspec-models:/models -v %CD%\out:/out llmos-lowspec /bench/run-speed.sh
rem MMfree CPU 시도 (1~4단계)
docker run --rm --cpuset-cpus=0,1 --cpus=2 --memory=3g --memory-swap=3g ^
  -v lowspec-models:/models -v %CD%\out:/out llmos-lowspec /bench/run-mmfree.sh
rem M4: 모델 쪽 CPU 0-1 / 3 GB, 하니스 쪽 CPU 2-3
bench\low-spec\run-m4.cmd qwen 4
bench\low-spec\run-m4.cmd bitnet 4
bench\low-spec\run-m4.cmd mmfree 1
```

- 요약 다시 보기: `python3 scripts/tool-change-test.py summary docs/low-spec/m4-*.jsonl`.
- SSH 세션에서는 Docker Desktop의 Windows 자격 증명 도우미가 `A specified logon session does not exist`로 실패한다. 그래서 익명 pull 전용 `DOCKER_CONFIG`를 따로 두고 썼다(사용자 설정은 바꾸지 않음).
- 모델 가중치는 저장소에 넣지 않는다. `fetch-models.sh`가 고정 리비전에서 받고 SHA256을 확인한다(0.5B, BitNet). MMfree는 Hub의 LFS 크기와 일치하는지만 확인했다.

## 하지 않은 것

- 기준 VM(Asterinas) 안에서 BitNet이나 MMfree를 돌리지 않았다. 정적 링크가 필요하다.
- 0.5B와 BitNet의 프롬프트 처리 속도를 긴 프롬프트로 따로 재지 않았다. TTFT는 31~32토큰 기준이다. M4의 질문 하나당 중앙값은 0.5B 2.3 s, BitNet 41.5 s, MMfree 50.1 s였다(도구 정의를 포함한 약 600토큰 프롬프트).
- BitNet TL2 커널, 스레드 4개, bitnet.cpp의 다른 모델(Falcon3-1.58bit 등)은 재지 않았다.
- MMfree 1.3B 이상, bfloat16, 전용 3진 커널은 재지 않았다.
- 7B나 4090 장비는 쓰지 않았다.
