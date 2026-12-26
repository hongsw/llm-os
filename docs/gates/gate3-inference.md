# 게이트 3: Rust NIF로 CPU 추론 엔진을 정적 링크하고 ext2 볼륨의 모델로 생성

결과: **통과** (2026-12-13). 엔진 두 개가 같은 `beam.smp`에 들어 있다.

| 엔진 | 위치 | 쓰임 |
|---|---|---|
| candle 0.11.1 (순수 Rust) | `native/llmos_nif/src/llm.rs` | 과제가 먼저 요구한 엔진. 0.5B는 통과, **7B는 Asterinas에서 실패** |
| llama.cpp `e73bdeb` (C++) | `native/llama_shim` + `native/llmos_nif/src/llama.rs` | candle이 7B에서 실패해 추가. 기본값(`llmos.engine=llama`) |

둘 다 Rust NIF를 거친다. 생성은 BEAM 스케줄러가 아니라 네이티브 스레드에서 돌고 토큰을 메시지(`{:llmos_token, job, text}` … `{:llmos_done, job, reason, stats}`)로 보낸다. 모델 로드만 dirty I/O 스케줄러를 쓴다. 생성 중 10 ms마다 도는 Elixir 타이머 프로세스가 멈추지 않는 것(`beam_ticks_10ms`)으로 스케줄러가 막히지 않음을 확인했다.

## 환경

linux-builder (Ryzen 5 7600, 6코어 12스레드, RAM 30 GB, GPU 없음, 다른 사용자와 공유), KVM, QEMU 10.0.13(`-cpu host,+x2apic`), 모델 볼륨은 ext2 raw 이미지(Asterinas는 NVMe, 리눅스 참조 커널은 virtio-blk). 측정값은 게스트 콘솔 로그에서 읽었다. `uptime`은 게스트 `/proc/uptime`, 즉 커널 진입 이후 시간이다. QEMU 실행부터의 벽시계 시간은 여기에 약 0.4초(컨테이너 기동 포함)를 더하면 된다.

셀프 테스트(`llmos.selftest=1`)는 프롬프트 41토큰("유니커널이 무엇인지 한 문장으로")에 대해 29~49토큰을 생성한다. 호스트가 공유 장비라 같은 조건에서도 생성 속도가 ±10% 정도 흔들린다.

## 소형 모델: Qwen2.5-0.5B-Instruct Q4_K_M (398 MB), 2 vCPU, 게스트 2 GB

| | Asterinas · llama.cpp | 리눅스 · llama.cpp | Asterinas · candle | 리눅스 · candle |
|---|---|---|---|---|
| 모델 로드 | 6.08 s | 0.34 s | 6.60 s | 1.19 s |
| 부팅 → 준비 완료 (uptime) | 7.39 s | 0.93 s | 7.91 s | 1.75 s |
| 부팅 → 첫 토큰 (uptime) | 7.66 s | 1.16 s | 8.91 s | 2.76 s |
| 프롬프트 처리 | 159 tok/s | 186 tok/s | 41 tok/s | 41 tok/s |
| 생성 | 53.1 tok/s | 56.3 tok/s | 23.7 tok/s | 27.5 tok/s |
| `beam.smp` RSS | 0.58 GB | 0.66 GB | 1.10 GB | 1.10 GB |

API와 앱 리스닝은 모델 로드와 무관하게 uptime 1.3초(Asterinas) / 0.6초(리눅스)에 시작한다.

## 목표 모델: Qwen2.5-7B-Instruct Q4_K_M (4.68 GB), llama.cpp

| 커널 | 게스트 RAM | vCPU | 로드 방식 | 부팅 → 준비 | 부팅 → 첫 토큰 | 프롬프트 | 생성 | RSS |
|---|---|---|---|---|---|---|---|---|
| Asterinas | 10 GB | 2 | mmap | 68.0 s | 70.4 s | 17.3 tok/s | 7.1 tok/s | 7.7 GB |
| Asterinas | 10 GB | 4 | mmap | 71.7 s | 73.2 s | 26.7 tok/s | 8.2 tok/s | 7.7 GB |
| Asterinas | 10 GB | 6 | mmap | 68.5 s | 69.7 s | 33.8 tok/s | 7.4 tok/s | 7.7 GB |
| Asterinas | 9 GB | 6 | mmap | 70.5 s | 71.6 s | 36.8 tok/s | 7.5 tok/s | 7.7 GB |
| Asterinas | 8 GB | 6 | mmap | 로드 중 `beam.smp` SIGSEGV (56초) | | | | |
| Asterinas | 12 GB | 6 | read | 86.3 s | 87.3 s | 41.5 tok/s | 9.6 tok/s | 4.9 GB |
| 리눅스 6.1 | 8 GB | 6 | mmap | 18.2 s | 19.2 s | 43.1 tok/s | 9.2 tok/s | 7.9 GB (MemAvailable 4.4 GB) |
| 리눅스 6.1 | 6 GB | 2 | mmap | 12.6 s | 14.8 s | 18.8 tok/s | 7.7 tok/s | 5.9 GB |

RSS는 mmap된 모델 페이지를 포함한다. HTTP로 여러 턴을 돌린 수치(첫 토큰까지 0.6초, 생성 8.5~9.3 tok/s)는 [게이트 4](gate4-serving-chat.md)에 있다.

읽는 법:

- **7B는 Asterinas에서 돈다. 게스트 9 GB 이상, 생성 7~9.6 tok/s.** 스트리밍 채팅으로 쓸 수 있는 속도라고 판단했다(한 문장 답이 3~5초).
- **vCPU 2개 초과는 동작한다**(4, 6개 확인). 프롬프트 처리는 코어 수를 따라 늘지만(17 → 27 → 34 tok/s) 생성은 2개에서 7.1, 4개에서 8.2로 거의 늘지 않는다. 듀얼 채널 DDR5의 메모리 대역폭이 한계로 보인다(추정, 따로 재지는 않았다). 물리 코어가 6개라 6 vCPU는 다른 사용자의 부하와 겹친다.
- **Asterinas의 추가 메모리는 앱의 두 번째 모델 복사가 아니다.** llama.cpp mmap은 파일 페이지를 모델 텐서로 직접 매핑한다. mmap의 `beam.smp` RSS는 7.7 GB(모델 4.68 GB 포함)이고, `llmos.load=read`의 RSS는 4.9 GB인데도 10 GB에서는 죽고 12 GB에서만 된다. 즉 RSS만으로 보이지 않는 파일-cache/VM 관리 공간이 압박 시 회수되지 않는 쪽이 원인이다. Linux는 6 GB에서 5.9 GB RSS와 4.4 GB MemAvailable로 통과하지만 Asterinas는 8 GB에서 56초 후 SIGSEGV, 9 GB부터 통과한다. 앱에서 mmap을 끄는 것은 해결책이 아니다(익명 read가 더 많은 총 RAM을 요구). Asterinas page-cache reclaim/메모리-accounting 문제로 보고하며, 커널 수정 없이는 **9 GB**를 최저치로 둔다.
- 2026-12-19 추가: 위 추가 메모리의 원인은 llama.cpp 재배열 사본의 원본 파일 페이지와 read/direct의 페이지 캐시를 Asterinas가 회수하지 않는 것이다. direct가 SIGSEGV였던 것은 ext2 O_DIRECT가 파일 끝에서 EINVAL을 내 buffered로 바뀌었기 때문이다. 측정과 줄이는 방법은 [asterinas-memory](../asterinas-memory.md).
- **Asterinas의 모델 로드는 느리다.** 4.68 GB가 준비 상태가 되는 데 66.7초, 약 **70 MB/s**다(68초 boot-to-ready의 98%). Linux의 12.6~18.2초와 비교해 3.7~5.3배 느리다. mmap 뒤 warm-up 한 토큰에서 파일 페이지를 실제로 읽으므로, 이 수치는 단순 mmap 호출 시간이 아니라 ext2/NVMe 읽기 경로의 비용이다. `llmos.probe=read`는 64 KiB·1 MiB·64 MiB buffered/direct `pread`를 콘솔에 기록하도록 추가했다. `llmos.load=direct`는 llama.cpp DIRECT_IO 경로도 노출하지만, 기존 Asterinas 8 GB 실험에서 SIGSEGV였고 기본값으로 승격하지 않았다. 이 워크스페이스에는 7B 볼륨이 없어 새 KVM probe 수치를 재현하지 못했으며, 70 MB/s의 병목을 더 빠르다고 주장하지 않는다.

후속 KVM 재현(2026-12-13, cold VM): 현재 Asterinas build에서는 같은 mmap load가 **129.2초**였다. `llmos.probe=read`의 첫 1 GiB O_DIRECT/64 MiB sweep은 **24.6 MB/s (41.6초)**, 이후 512 MiB/1 MiB와 128 MiB/64 KiB sweep은 각각 2750/4336 MB/s였다. buffered 256 MiB sweep은 1 MiB와 64 KiB 모두 약 **42 MB/s**였다. 즉 첫 cold ext2/NVMe read가 병목이며 이후 결과는 cache 영향을 받는다; request size만 키워 기본 load를 빠르게 만들었다고 볼 수 없다.

### candle로 7B를 돌린 결과 (엔진을 바꾼 이유)

| 커널 | 게스트 | 결과 |
|---|---|---|
| 리눅스 6.1 | 16 GB, 6 vCPU | 로드 29.4 s, 첫 토큰 uptime 45.5 s, 프롬프트 2.6 tok/s, 생성 5.4 tok/s, RSS 11.8 GB |
| 리눅스 6.1 | 10 GB | 첫 forward에서 OOM kill |
| Asterinas | 10 GB, 14 GB | 로드 중 SIGSEGV |

candle은 GGUF를 전부 익명 메모리로 읽어 RSS가 모델의 2.5배가 되고, 양자화 커널도 llama.cpp보다 느리다(0.5B에서 생성 2배, 프롬프트 4배 차이). 4 GB 이후 오프셋의 읽기 자체는 Asterinas에서 정상임을 따로 확인했다(호스트와 `pread` 결과 일치).

## Asterinas에서 llama.cpp를 돌리며 고친 것

두 가지 모두 증상은 같았다. 프롬프트 처리는 정상인데 토큰 하나에 3~5초(0.2~0.3 tok/s).

1. **스레드 풀을 붙이지 않으면 ggml이 `llama_decode`마다, 즉 토큰마다 스레드를 n-1개 만들고 join한다.** 리눅스에서는 티가 안 나지만 Asterinas에서는 스레드당 약 0.7초가 들었다(2스레드 1.35 tok/s, 6스레드 0.29 tok/s). `ggml_threadpool_new` + `llama_attach_threadpool`로 모델 수명 동안 풀 하나를 쓴다.
2. **Asterinas는 스레드의 CPU를 생성 시점에 한 번 정하고 옮기지 않는다.** `kernel/core/src/sched/sched_class/mod.rs`의 `select_cpu`는 `last_cpu`가 있으면 그대로 돌려주고, 처음일 때만 실행 대기열이 가장 짧은 CPU를 고른다(동률이면 라운드 로빈). 잠든 스레드는 대기열 길이에 잡히지 않는다. `sched_setaffinity`는 값만 저장한다(소스 주석: "the scheduler is not ready for migration yet"). ggml 스레드는 그래프 노드마다 서로를 스핀하며 기다리므로, 둘이 한 CPU에 놓이면 노드마다 타임 슬라이스 하나를 잃는다. 요청마다 새 스레드에서 생성을 돌리던 구조에서는 그 스레드가 잠든 풀 워커의 CPU에 놓여 두 번째 요청부터 느려졌다. 지금은 **모델당 네이티브 스레드 하나가 로드, 풀 생성, 모든 생성을 맡는다.** 로드 시점에 그 스레드와 워커들이 연달아 생성되므로 CPU에 고르게 퍼진다. 이후 0.5B로 9턴, 7B로 9턴을 돌려 속도가 유지되는 것을 확인했다.

남은 위험: 풀 생성 순간 다른 스레드가 바쁘면 워커 둘이 한 CPU에 놓일 수 있고, 그러면 재부팅 전까지 느리다. 수정 후 Asterinas 부팅 10회에서는 발생하지 않았다. 근본 해결은 커널의 스레드 이동 지원이다. **2026-12-26: 화면(Flutter)을 켜면 실제로 자주 일어났다.** 지금은 풀을 만든 뒤 스레드가 놓인 CPU를 확인하고, 겹치면 다시 만든다([thread-placement.md](thread-placement.md)).

그 밖에:

- 로드 끝에 토큰 하나를 미리 돌린다. mmap에서는 이것이 실제로 가중치를 볼륨에서 읽어 오는 단계라, 하지 않으면 첫 요청이 13초 늦는다. "준비 완료"가 실제 준비를 뜻하게 했다.
- musl의 기본 스레드 스택은 128 kB다. ggml 워커용으로 `pthread_setattr_default_np`로 4 MB를 준다.
- llama.cpp는 `-march=native` 없이 AVX2·FMA·F16C·BMI2 고정, OpenMP 없이 pthread로 빌드한다. C++ 런타임은 sysroot의 정적 `libstdc++`(Alpine 3.22, gcc 14.2)로, BEAM JIT(asmjit)가 이미 쓰고 있어 추가 설정이 없었다.
- `llmos.load=direct`(O_DIRECT)는 Asterinas 8 GB에서 SIGSEGV였다. 더 조사하지 않았다.

## 커널 명령줄 옵션

| 옵션 | 기본값 | 뜻 |
|---|---|---|
| `llmos.engine=llama\|candle` | `llama` | 추론 엔진 |
| `llmos.model=/data/models/x.gguf` | `/data/models`의 첫 `*.gguf` | 모델 파일 |
| `llmos.ctx=N` | 4096 | 컨텍스트 토큰 수 (llama) |
| `llmos.threads=N` | vCPU 수 | 추론 스레드 수 (llama) |
| `llmos.load=mmap\|read\|direct` | `mmap` | GGUF 로드 방식 (llama). read는 프롬프트·생성이 조금 빠르지만 Asterinas에서 메모리가 3 GB 더 든다 |
| `llmos.repack=0` | 켬 | llama.cpp 가중치 재배열(CPU_REPACK) 끄기. 재배열 사본(7B 2976.75 MiB)이 생기지 않는다. [asterinas-memory](../asterinas-memory.md) |
| `llmos.memlog=MS` | 꺼짐 | MS 밀리초마다 `LLMOS mem` 줄(`/proc/meminfo`, `beam.smp` RSS)을 콘솔에 출력 |
| `llmos.probe=read\|dio` | 꺼짐 | 모델을 로드하지 않고 파일 read path를 측정한다. `read`는 여러 request size, `dio`는 64 MiB O_DIRECT sweep |
| `llmos.queue=N` | `8` | 생성 FIFO의 대기 한도(0~1024). 꽉 차면 API가 429를 반환 |
| `llmos.selftest=1` | 꺼짐 | 부팅 후 한 번 생성하고 수치를 콘솔에 출력 |
| `llmos.port=N` | 8080 | HTTP 포트 |

## 재현

```sh
scripts/build.sh all                       # 이미지 + 두 커널 (처음 약 20분, 이후 수 분)
scripts/fetch-model.sh 0.5b && scripts/mkmodel-volume.sh
scripts/fetch-model.sh 7b   && LABEL=llmos-models-7b scripts/mkmodel-volume.sh build/models-7b build/model-7b.raw

# 소형 모델 (KERNEL=linux 로 참조 커널, llmos.engine=candle 로 candle)
MEM=2G SMP=2 scripts/boot-test.sh g3 120 "LLMOS selftest done" llmos.selftest=1
# 7B
MODEL_IMG=build/model-7b.raw MEM=10G SMP=6 scripts/boot-test.sh g3-7b 400 "LLMOS selftest done" llmos.selftest=1
grep LLMOS build/logs/g3-7b.log
```

모델은 저장소에 없다. `scripts/fetch-model.sh`가 Hugging Face의 고정 리비전에서 받아 `models/SHA256SUMS`와 대조한다.
