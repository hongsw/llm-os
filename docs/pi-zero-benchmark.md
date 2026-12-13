# Raspberry Pi Zero W 처리 속도 실측 (2026-12-13)

`cmini01.local`에서 로컬 추론 속도를 재고, Windows NucBoxG3 VirtualBox VM v2(qwen2.5-0.5b q4, 2 vCPU, CPU only, 생성 4.4~7.2 tok/s, 첫 토큰 0.5~1.9 s)를 1.0x로 둔 상대 속도로 정리한다.

결론: Pi Zero W는 135M 모델로도 생성 0.42 tok/s, 첫 토큰 44~52초다. 모델이 3.6배 작은데도 VM보다 10~17배 느리고, 같은 qwen2.5-0.5b는 RAM에 들어가지 않는다. 로컬 추론 노드로는 쓸 수 없고 원격 endpoint의 client로만 쓴다.

## 상대 속도 (기준 VM = 1.0x)

배수는 생성 tok/s 기준이고 VM 범위 4.4~7.2 tok/s의 양 끝으로 나눈 값이다.

| 기기 / 모델 | 스레드 | 프롬프트 tok/s | 생성 tok/s | 첫 토큰 | 최대 RSS | VM 대비 생성 속도 | 종류 |
|---|---|---|---|---|---|---|---|
| NucBoxG3 VM v2 / qwen2.5-0.5b q4 | 2 vCPU | – | 4.4~7.2 | 0.5~1.9 s | – | **1.0x** | 기준(주어진 값) |
| Pi Zero W / SmolLM2-135M Q4_K_M | 1 | 0.60 | 0.42 (0.41~0.42) | 43.6~52.0 s (중앙 47.0 s) | 131 MiB | **0.058~0.095x** (10~17배 느림) | 실측, 모델 다름 |
| Pi Zero W / qwen2.5-0.5b q4 | 1 | 약 0.19 | 약 0.13 | 약 2.5분 | 535 MiB 필요 | **0.018~0.030x** (33~54배 느림) | 추정, 실행 불가 |
| Mac M4 Pro / qwen2.5-0.5b Q4_K_M | 2 | 188 | 108.5 | 0.15 s | 536 MiB | 15~25x | 실측, 같은 모델 |
| Mac M4 Pro / qwen2.5-0.5b Q4_K_M | 1 | 97 | 72.0 | 0.29 s | 537 MiB | 10~16x | 실측, 같은 모델 |
| Mac M4 Pro / SmolLM2-135M Q4_K_M | 1 | 314 | 227.6 | 0.09 s | 139 MiB | 32~52x | 실측, 모델 다름 |

읽는 법과 한계:

- **Pi와 VM은 직접 비교가 안 된다.** Pi에서 돌린 모델(135M)은 VM의 모델(494M)과 다르다. 직접 비교가 되는 것은 같은 모델·같은 바이너리·같은 프롬프트로 잰 Pi와 Mac뿐이다: Mac 1스레드가 Pi보다 생성 **542배**, 프롬프트 **523배** 빠르다.
- Pi의 qwen2.5-0.5b 행은 **추정**이다. Mac 1스레드에서 두 모델의 속도 비(생성 3.16배, 프롬프트 3.23배)를 Pi 실측에 곱했다. NEON이 없는 Pi에서 이 비가 그대로라는 보장은 없고, 실제로는 RAM 부족으로 스왑이 걸려 더 느리다.
- 첫 토큰은 프롬프트 25~30토큰을 처리한 뒤 첫 글자가 나올 때까지다. Pi는 프로세스 시작부터 잰 값과 모델 로드 후 값이 0.2초 안쪽으로 같다(프롬프트 처리가 전부를 차지한다). VM 기준값 대비 23~104배 느리다.
- Mac의 qwen 행은 VM과 같은 계열 모델이지만 양자화 파일·llama.cpp 버전·서빙 경로(VM은 HTTP 서빙)가 같다고 확인하지 않았다. 참고용이다.
- 생성 토큰 수는 64로 고정했고(EOS 무시, greedy) llama.cpp 집계상 63회 decode로 나뉜다. 문항 5개, 각 1회.

## Pi 하드웨어

| 항목 | 값 |
|---|---|
| 모델 | Raspberry Pi Zero W Rev 1.1 (BCM2835, revision 9000c1) |
| CPU | ARM1176JZF-S (part 0xb76), ARMv6, 1코어, 32비트 userspace |
| 클럭 | 700~1000 MHz (ondemand), 부하 중 1000 MHz 실측 (`arm_freq=1000`) |
| SIMD | VFPv2만 있음. **NEON 없음** (`Features: half thumb fastmult vfp edsp java tls`) |
| 메모리 | 426 MiB, 가용 298~322 MiB, 스왑 425 MiB |
| 온도 / 스로틀링 | 대기 38.5 °C, 빌드·추론 중 최고 44.4 °C, `throttled=0x0` 유지 |
| OS / 도구 | Raspbian 13 (trixie), kernel 6.18.50, gcc 14.2, make. `cmake`, `git` 없음 |

## qwen2.5-0.5b q4가 안 되는 근거

- 공식 `qwen2.5-0.5b-instruct-q4_k_m.gguf`는 491,400,032바이트(469 MiB)로 Pi 전체 RAM 426 MiB보다 크다.
- Mac에서 같은 조건(컨텍스트 512)으로 돌린 최대 RSS가 535~537 MiB다. Pi 가용 메모리 약 300 MiB의 1.8배다.
- 스왑 425 MiB를 합치면 주소 공간에는 들어가지만 가중치를 매 토큰 SD 카드에서 다시 읽게 된다. 스왑 확대는 금지 조건이라 시도하지 않았다.

## 빌드

| 단계 | 소요 | 결과 |
|---|---|---|
| `make llama-cli` (llama.cpp b4000, `-O3`, 1스레드) | 3601 s | 1시간 제한으로 중단. `common/arg.o` 컴파일 중이었고 CLI용 파일 9개가 남았다 |
| 최소 드라이버 `llama-mini` 컴파일·링크 | 17 s | 성공 (ARMv6KZ, VFPv2, 32비트 ELF) |
| **합계** | **3618 s** | `llama-cli`는 끝내 만들지 못했다 |

- OOM은 없었다. 빌드 중 가용 메모리 최저 19 MiB, 스왑 최대 149 MiB.
- 오래 걸린 파일: `src/llama.cpp` 1205 s, `ggml.c` 314 s, `common.cpp` 313 s, `ggml-quants.c` 303 s. 같은 빌드가 Mac에서는 CPU 시간 46 s다.
- b4000 Makefile의 armv6 분기는 `-mfpu=neon-fp-armv8`을 쓴다. Pi Zero에는 NEON이 없어 `-mcpu=arm1176jzf-s -mfpu=vfp -mfloat-abi=hard`로 바꿨다. `GGML_NO_OPENMP=1 GGML_NO_LLAMAFILE=1`.
- 완성된 핵심 오브젝트(ggml, llama, unicode)에 [`native/pi-bench/llama-mini.cpp`](../native/pi-bench/llama-mini.cpp)를 링크해 측정했다. `llama.h`만 쓰는 greedy 드라이버다. Mac에서 `llama-cli`와 속도가 같음을 확인했다(생성 229.0 대 227.6 tok/s, 프롬프트 311 대 314 tok/s). EOS 이후 이어지는 텍스트는 서로 다르다.

## 재현

```sh
# llama.cpp b4000을 빌드한 디렉터리에서 (Pi는 위 플래그 추가)
c++ -std=c++11 -O3 -pthread -Iinclude -Iggml/include native/pi-bench/llama-mini.cpp \
  ggml/src/ggml{,-alloc,-backend,-quants,-aarch64,-amx}.o \
  src/{llama,llama-vocab,llama-grammar,llama-sampling,unicode,unicode-data}.o -o llama-mini
python3 scripts/pi-llama-bench.py --cli ./llama-mini --model SmolLM2-135M-Instruct-Q4_K_M.gguf --threads 1
```

모델은 `bartowski/SmolLM2-135M-Instruct-GGUF`의 Q4_K_M(105,454,432바이트, sha256 `2e8040ce…68c2d`)이다. `llama-mini` 사용 시 출력의 `load=` 값은 프롬프트 처리 시간을 포함하므로 쓰지 않는다.

## 원격 경로

접근 가능한 llm-os endpoint가 없어 응답 시간은 재지 못했다.

- Pi에서 `pi-openai-probe.py --endpoint http://nucboxg3.local:18080 --chat hello`는 이름 해석 실패(`Name or service not known`)로 `FAIL`, exit 1.
- Mac에서도 `nucboxg3`의 18080 포트가 응답하지 않았고, Mac 로컬에 떠 있는 llm-os도 없었다.
- `--mock --chat hello`는 Pi에서 2.5~3.1 s에 `PASS`했다. Python 기동과 loopback HTTP 2회가 포함된 Pi 쪽 고정 비용이며 원격 llm-os의 증거가 아니다.

실측에 필요한 것:

1. llm-os(또는 OpenAI 호환 서버)가 떠 있고 loopback이 아닌 주소에 바인드되어 있을 것. VirtualBox VM이면 18080 포트 포워딩과 Windows 방화벽 허용.
2. Pi에서 닿는 경로. Pi는 `wlan0`(LAN)만 있고 Tailscale이 없다. 같은 LAN의 IP를 쓰거나 Pi에 Tailscale을 설치해야 한다.
3. 인증을 켰다면 `LLMOS_API_KEY`.

## 원시 자료

- [`pi-bench/logs/`](pi-bench/logs/): Pi·Mac 측정 로그와 JSON, Pi 빌드 로그, probe 로그
- [`pi-bench/pi-zero-bench-terminal.png`](pi-bench/pi-zero-bench-terminal.png): 위 로그를 터미널 모양으로 렌더링한 이미지(실시간 화면 캡처가 아니다)

Pi의 작업 디렉터리 `~/llmos-bench`(235 MB)는 측정 뒤 지웠다. OS 설정, 스왑, 시스템 패키지는 건드리지 않았다.
