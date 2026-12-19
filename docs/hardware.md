# 하드웨어 티어

llm-os가 어떤 장비에서 무엇을 서빙할 수 있는지를 다섯 단계로 정리한다. 티어 1~4는 [Magnitude](https://github.com/magnitudedev/magnitude) README의 벤치마크 그림(커밋 `6e51686`, `assets/benchmarks/machines-light.svg`)에 나오는 네 장비 구성을 그대로 가져왔고, 티어 0은 지금 개발에 쓰는 장비다.

**직접 측정한 것은 티어 0뿐이다.** 티어 1~4의 사양은 제조사 문서 등 출처를 달았고, 확인하지 못한 것은 "미확인"으로 적었다. 티어 1~4의 속도 수치는 적지 않았다. Magnitude가 그 장비들에서 낸 수치는 Magnitude 엔진의 것이고 llm-os에서 재 본 적이 없다.

아키텍처별 드라이버 유무를 한 표로 본 것: [architecture.md 5절](architecture.md#5-아키텍처별-지원).

## 지금 llm-os가 요구하는 것 (공통 제약)

| 제약 | 근거 |
|---|---|
| 게스트는 **x86-64만**. AVX2·FMA·F16C·BMI2 필요 | 업스트림 elixir_unikernel이 x86-64 전용(`README`, `docs/PLAN.md` 2절). NIF와 llama.cpp를 x86-64-v3로 빌드한다(`builder/Dockerfile`) |
| 장치는 **virtio와 NVMe뿐, GPU 없음** | Asterinas에 GPU 드라이버가 없다. 추론은 CPU 전용 |
| **`dlopen` 없음** | 네이티브 코드는 전부 `beam.smp`에 정적 링크([게이트 2](gates/gate2-static-nif.md)) |
| vCPU는 **6개까지 확인** | 업스트림은 2개까지만 검증. 2·4·6개를 직접 쟀다([게이트 3](gates/gate3-inference.md)). 6개를 넘는 구성은 미확인 |
| 메모리는 **모델 파일 크기의 약 2배** | Asterinas에서 4.68 GB 모델이 8 GB 게스트에서 죽고 9 GB에서 돈다(게이트 3). 리눅스 참조 커널에서는 6 GB로 충분 |
| 모델 전체가 RAM에 올라가야 한다 | SSD에서 일부만 읽어 가며 추론하는 경로가 없다 |

GPU 티어(2, 4)에서 GPU를 쓰려면 넘어야 할 것:

1. 호스트에서 VFIO로 GPU를 게스트에 넘긴다(IOMMU 필요).
2. 게스트 커널에 NVIDIA 드라이버가 있어야 한다. NVIDIA의 커널 모듈은 리눅스용이고 Asterinas용은 없다. 이것이 가장 큰 벽이다. 리눅스 참조 커널로 가면 "커널도 Rust"라는 전제를 버리게 된다.
3. 사용자 공간의 CUDA 드라이버 API(`libcuda.so`)는 드라이버와 함께 배포되는 공유 라이브러리이고 프로그램이 실행 중에 동적으로 불러 쓴다. 정적 링크용 아카이브는 배포되지 않는 것으로 알고 있다(미확인: NVIDIA 문서에서 직접 확인하지 않았다). 그렇다면 `dlopen` 없는 정적 `beam.smp`와 정면으로 충돌한다.

ARM 티어(1, 3)는 게스트를 AArch64로 포팅해야 한다. 필요한 것: Asterinas의 AArch64 지원(공식 문서의 지원 표에는 x86-64, RISC-V 64, LoongArch 64만 있고, 0.19에서 AArch64가 Tier 2로 추가됐다는 것은 블로그 글 하나뿐이라 미확인), 업스트림 Asterinas 패치 9개와 `/init`의 포팅, ERTS·OpenSSL의 aarch64-musl 크로스 빌드, llama.cpp의 NEON 빌드. x86-64 게스트를 ARM 호스트에서 에뮬레이션(QEMU TCG)으로 돌릴 수는 있지만 추론에는 쓸 수 없는 속도다(부팅만 해도 업스트림 문서의 TCG 수치가 우리가 잰 KVM 수치의 2~3배다).

RISC-V 64는 QEMU `virt`(TCG)에서 게이트웨이 모드까지 동작을 확인했다(내장 추론 없음). 실물 보드에 필요한 드라이버와 RVV 보드 후보는 [riscv.md](riscv.md).

## 모델 후보와 크기

조밀(dense) 모델은 Qwen2.5-Instruct의 GGUF Q4_K_M을 기준으로 삼았다. 파일 크기는 Hugging Face 저장소에서 읽은 값이다.

| 모델 | Q4_K_M 파일 | Asterinas 게스트 RAM 추정 (파일 × 2) |
|---|---|---|
| Qwen2.5-7B-Instruct | 4.68 GB | 9 GB (**측정**) |
| Qwen2.5-14B-Instruct | 8.99 GB | 약 18 GB |
| Qwen2.5-32B-Instruct | 19.85 GB | 약 40 GB |
| Qwen2.5-72B-Instruct | 47.42 GB | 약 95 GB |

7B 외의 RAM은 7B 한 점에서 비례로 늘린 추정이고 돌려 본 적이 없다. CPU 생성 속도는 토큰마다 가중치 전체를 읽는 메모리 대역폭에 묶이므로 같은 장비에서 대략 파일 크기에 반비례할 것으로 본다(추정).

MoE: Magnitude 그림은 티어 1·2에 Qwen 3.8 Flash Next, 티어 3·4에 DeepSeek V4.1 Flash를 짝지었다. 검색으로 찾은 모델 카드들은 전자를 약 125B MoE + 51B n-gram 테이블, 후자를 552B 백본으로 설명한다(저장소마다 수치가 조금씩 다르고 직접 확인하지 못했다. 미확인). 어느 쪽이든 Q4 파일이 해당 티어의 메모리보다 크다. Magnitude는 활성 전문가만 VRAM·RAM에 두고 나머지를 NVMe에서 미리 읽어 오는 방식으로 이를 돌린다고 설명한다. **llm-os에는 그런 경로가 없고, 지금 쓰는 llama.cpp가 이 아키텍처들을 읽을 수 있는지도 미확인이다.** 따라서 아래 표의 "MoE" 칸은 전부 "지금은 불가"다. 가능하게 하려면 Magnitude 엔진(Rust, Apache-2.0)을 `beam.smp`에 정적 링크해 넣는 별도 검증이 필요하다. 소스를 훑어본 바로는 Cranelift JIT, O_DIRECT와 io_uring 의존, glibc 전제가 걸림돌로 보였고 실제로 시도하지는 않았다.

## 티어 0: linux-builder (현재 개발 장비, 측정 완료)

| 항목 | 값 | 출처 |
|---|---|---|
| CPU | AMD Ryzen 5 7600, x86-64, 6코어 12스레드, AVX2·AVX-512 | `lscpu`, `/proc/cpuinfo` 직접 확인. 코어 수는 AMD 제품 페이지와 일치 [1] |
| 메모리 | 30 GB (다른 사용자와 공유) | `free` |
| 가속기 | GeForce RTX 4090 24 GB. 게스트는 쓰지 못하고 호스트의 다른 서비스와 나눠 씀 | `nvidia-smi` |
| 저장 | 모델 볼륨은 호스트 파일 시스템 위의 raw 이미지 | 디스크 종류 미확인 |
| 경로 | CPU 전용, KVM 게스트 | |

서빙 모델: **Qwen2.5-7B-Instruct Q4_K_M** (조밀 기준선이자 이 장비에서 다른 사용자 몫을 남기고 올릴 수 있는 최대). 14B는 게스트 18 GB 추정이라 공유 장비에서는 무리다.

측정(Asterinas, llama.cpp, 자세한 표는 게이트 3·4):

| 게스트 | 부팅 → 준비 | 생성 | 프롬프트 처리 |
|---|---|---|---|
| 10 GB, 2 vCPU | 68 s | 7.1 tok/s | 17 tok/s |
| 10 GB, 4 vCPU | 72 s | 8.2 tok/s | 27 tok/s |
| 10 GB, 6 vCPU | 68 s | 7.4~9.3 tok/s | 34~38 tok/s |
| 12 GB, 6 vCPU, read 로드 | 86 s | 9.6 tok/s | 42 tok/s |

판정: **동작한다.** 7B 채팅을 초당 7~9토큰으로 서빙한다. 다만 Asterinas mmap은 8 GB에서 실패하고 9 GB가 실측 최저치다. mmap RSS 7.7 GB와 read RSS 4.9 GB의 차이는 모델 이중 복사가 아니라 파일-cache/VM reclaim 압박의 징후이며, read는 오히려 12 GB가 필요하다. 준비까지 66.7초(약 70 MB/s)가 68초 boot-to-ready의 98%를 차지한다; `llmos.probe=read`로 ext2/NVMe request-size별 진단은 가능하지만, 새 7B 재측정은 모델 volume이 있는 linux-builder에서 해야 한다.

## 티어 1: Mac mini M5 Pro, 통합 메모리 48 GB, 내장 SSD

| 항목 | 값 | 출처 |
|---|---|---|
| CPU | Apple M5 Pro, **ARM64**. 15코어 또는 18코어 구성 | Apple 사양 페이지 [2] (검색 요약으로 확인. 같은 페이지에 M6 행이 섞여 있어 세부 수치는 재확인 필요) |
| 메모리 | 통합 메모리 48 GB (기본 24 GB에서 선택 사양) | [2] |
| 가속기 | 내장 GPU 16코어 또는 20코어 (Metal) | [2] |
| 저장 | 내장 SSD 1~8 TB | [2] |
| 경로 | 통합 메모리. 호스트에서는 Metal, 게스트에서는 CPU만 | |

서빙 모델: 조밀 기준선 7B. 메모리로는 Qwen2.5-32B Q4_K_M(19.85 GB, 게스트 약 40 GB 추정)까지 들어간다. 72B(47.4 GB)는 48 GB에 안 들어간다. MoE는 지금 불가.

판정: **지금은 불가.** x86-64 게스트를 하드웨어 가상화로 돌릴 수 없다(Apple Silicon의 가상화는 ARM64 게스트용). AArch64 게스트 포팅이 선행 조건이다. 포팅해도 게스트에서 Apple GPU를 쓸 방법이 없어 CPU(NEON) 추론이 된다.

## 티어 2: RTX 3090 24 GB + 시스템 RAM 64 GB + PCIe 4.0 SSD

| 항목 | 값 | 출처 |
|---|---|---|
| CPU | 그림에 명시 없음. x86-64 데스크톱으로 가정 | 미확인 |
| 메모리 | 시스템 RAM 64 GB | Magnitude 그림 |
| 가속기 | GeForce RTX 3090, 24 GB GDDR6X, CUDA 코어 10,496개 | NVIDIA 제품 페이지 [3] |
| 저장 | PCIe 4.0 NVMe SSD | Magnitude 그림 |
| 경로 | 지금: CPU 전용. 목표: GPU 패스스루 | |

서빙 모델: 조밀 기준선 7B. CPU 경로로는 RAM 64 GB에 32B Q4_K_M(게스트 약 40 GB 추정)까지. GPU를 쓸 수 있다면 32B Q4_K_M(19.85 GB)이 VRAM 24 GB에 들어간다(KV 캐시 여유는 빠듯하다. 산술일 뿐 미측정). MoE는 지금 불가.

판정: **CPU 전용으로는 지금 동작할 것이다**(x86-64, AVX2가 있는 CPU라면 티어 0과 같은 이미지. 이 장비에서 돌려 보지는 않았다). **GPU는 쓸 수 없다.** 위 "GPU 티어에서 넘어야 할 것" 세 가지가 전부 미해결이고, 그중 Asterinas용 NVIDIA 드라이버 부재와 CUDA의 동적 로딩은 이 프로젝트의 전제(정적 링크, `dlopen` 없음)와 충돌한다. 3090을 사 놓고 CPU로만 도는 구성이 된다.

## 티어 3: DGX Spark, 통합 메모리 128 GB, 내장 SSD

| 항목 | 값 | 출처 |
|---|---|---|
| CPU | NVIDIA GB10, **ARM64** 20코어 (Cortex-X925 10개 + Cortex-A725 10개) | NVIDIA 하드웨어 문서 [4] |
| 메모리 | LPDDR5x 통합 메모리 128 GB | [4] |
| 가속기 | GB10 내장 Blackwell GPU (CPU와 메모리 공유) | [4], [5] |
| 저장 | NVMe M.2 1 TB 또는 4 TB | [4] (판매처마다 2 TB, 4 TB 표기가 달라 구성별 재확인 필요) |
| 경로 | 통합 메모리. 호스트에서는 CUDA, 게스트에서는 CPU만 | |

서빙 모델: 조밀 기준선 7B. 메모리로는 Qwen2.5-72B Q4_K_M(47.42 GB, 게스트 약 95 GB 추정)이 들어가는 유일한 티어다. MoE는 지금 불가.

판정: **지금은 불가.** ARM64라 AArch64 게스트 포팅이 선행 조건이다. 이 장비의 OS에서 KVM을 쓸 수 있는지, 내장 GPU를 게스트로 넘길 수 있는지는 미확인이다. GPU가 CPU와 한 칩이고 메모리를 공유하므로 PCI 카드처럼 통째로 넘기는 방식은 맞지 않을 것으로 본다(추정). 포팅해도 CPU 추론이 된다.

## 티어 4: RTX 5090 32 GB + 시스템 RAM 64 GB + PCIe 5.0 SSD

| 항목 | 값 | 출처 |
|---|---|---|
| CPU | 그림에 명시 없음. x86-64 데스크톱으로 가정 | 미확인 |
| 메모리 | 시스템 RAM 64 GB | Magnitude 그림 |
| 가속기 | GeForce RTX 5090, 32 GB GDDR7 | NVIDIA 제품 페이지 [6] |
| 저장 | PCIe 5.0 NVMe SSD | Magnitude 그림 |
| 경로 | 지금: CPU 전용. 목표: GPU 패스스루 | |

서빙 모델: 티어 2와 같다. GPU를 쓸 수 있다면 32B Q4_K_M이 VRAM 32 GB에 여유 있게 들어가고, 72B(47.4 GB)는 VRAM에 안 들어가 CPU와 나눠 실어야 한다. MoE는 지금 불가.

판정: 티어 2와 같다. **CPU 전용으로는 동작할 것이고(미실행), GPU는 쓸 수 없다.** PCIe 5.0 SSD의 이점도 지금은 모델 로드 시간에만 닿는데, Asterinas의 로드 속도가 약 70 MB/s로 디스크가 아니라 게스트 쪽에서 막혀 있다(게이트 3).

## 요약

| 티어 | 아키텍처 | 오늘 llm-os로 | 막는 것 |
|---|---|---|---|
| 0 linux-builder | x86-64, GPU 없음 | **동작, 7B 7~9 tok/s (측정)** | 메모리(공유 30 GB), 로드 속도 |
| 1 Mac mini M5 Pro 48 GB | ARM64 | 불가 | AArch64 게스트 포팅, 게스트에서 Metal 불가 |
| 2 RTX 3090 + 64 GB | x86-64 (가정) | CPU 전용만 (미실행) | Asterinas용 NVIDIA 드라이버 없음, CUDA 동적 로딩 vs `dlopen` 없음, VFIO |
| 3 DGX Spark 128 GB | ARM64 | 불가 | AArch64 게스트 포팅, 내장 GPU 패스스루 미확인 |
| 4 RTX 5090 + 64 GB | x86-64 (가정) | CPU 전용만 (미실행) | 티어 2와 같음 |

가장 싸게 범위를 넓히는 순서(제안): ① 티어 2·4급 x86-64 장비에서 CPU 전용으로 14B·32B를 실제로 재 본다(코드 변경 없음). ② AArch64 포팅 가능성 조사(Asterinas 지원 상태 확인이 먼저). ③ GPU는 커널 전제를 다시 정한 뒤에 판단한다.

## 출처

1. AMD Ryzen 5 7600 제품 페이지: https://www.amd.com/en/products/processors/desktops/ryzen/7000-series/amd-ryzen-5-7600.html (6코어 12스레드. AVX-512는 장비의 `/proc/cpuinfo`에서 확인)
2. Apple Mac mini 기술 사양: https://www.apple.com/mac-mini/specs/ , https://support.apple.com/128108
3. NVIDIA GeForce RTX 3090: https://www.nvidia.com/en-us/geforce/graphics-cards/30-series/rtx-3090/
4. NVIDIA DGX Spark 하드웨어 개요: https://docs.nvidia.com/dgx/dgx-spark/hardware.html
5. The Register, GB10 해설: https://www.theregister.com/2025/08/27/nvidia_blackwell_gb10/
6. NVIDIA GeForce RTX 5090: https://www.nvidia.com/en-us/geforce/graphics-cards/50-series/rtx-5090/
7. Magnitude README와 벤치마크 그림: https://github.com/magnitudedev/magnitude
8. 모델 파일 크기: https://huggingface.co/bartowski/Qwen2.5-7B-Instruct-GGUF , https://huggingface.co/bartowski/Qwen2.5-14B-Instruct-GGUF , https://huggingface.co/bartowski/Qwen2.5-32B-Instruct-GGUF , https://huggingface.co/bartowski/Qwen2.5-72B-Instruct-GGUF
9. Asterinas 지원 아키텍처: https://asterinas.github.io/book/kernel/ (AArch64 Tier 2 언급은 https://blog.stackademic.com/a-rust-based-operating-system-just-reached-a-new-milestone-asterinas-0-19-4059433e4b2d 뿐, 미확인)
10. MoE 모델 설명(미확인): https://huggingface.co/unsloth/Qwen3.8-Flash-Next-GGUF , https://unsloth.ai/docs/models/deepseek-v4.1-flash

출처 2~6, 9, 10은 웹 검색 결과의 요약으로 확인한 것이고 각 페이지를 끝까지 읽어 대조하지는 않았다.
