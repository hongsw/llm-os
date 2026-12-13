# M2 아키텍처 설계: capability 마이크로커널 위의 BEAM 제어 평면

> 상태: 제안(오너 후보 선택 전) · 기준일: 2026-12-14 · 범위: 설계와 검증 계획만, 구현 변경 없음

## 1. 결정이 필요한 한 줄

**권장 후보는 `seL4 Microkit + Rust userspace + AtomVM 부트스트랩 + ERTS-on-musl 정식 런타임`이다.** 이는 목표의 capability 격리와 유저 공간 드라이버에 가장 잘 맞고 Rust 지원도 공식 제공한다. 단, seL4의 Ring 0 커널 본체는 Rust가 아니라 검증된 C이므로, “Layer 1 *본체*도 Rust `no_std`여야 한다”가 절대 조건이면 이 권장안은 조건부 탈락이며, 그때는 새 Rust 마이크로커널을 만드는 별도 연구/구현 프로젝트로 범위를 재승인해야 한다.

M2는 현재 제품을 교체하는 약속이 아니다. 먼저 QEMU에서 아래 아키텍처의 위험을 순서대로 없애고, LLM 서빙 이식은 마지막 게이트 뒤에만 시작한다.

## 2. 목표 구조와 경계

| 계층 | 책임 | 신뢰/실행 경계 | 이번 설계의 원칙 |
|---|---|---|---|
| L0 | UEFI 부트로더, 커널/초기 사용자 이미지 검증·적재 | 펌웨어 → 커널 | Secure Boot/서명 검증은 후속 보안 마일스톤; M2에서는 측정 가능한 부팅 체인만 우선 |
| L1 | 페이지 테이블, capability 객체/권한, 최소 스케줄러, IPC, IRQ 전달 | Ring 0 | 정책·프로토콜·드라이버 코드를 넣지 않는다. IRQ를 받으면 capability가 있는 L2 엔드포인트를 깨운다 |
| L2 | Rust 사용자 공간: NVMe/NIC 드라이버, block/net 서비스, BEAM 호스트, 포트/NIF 경계, 고정 지연 경로 | Ring 3 protection domain | DMA 버퍼와 MMIO/IRQ 권한은 최소 capability로 분리한다. 실시간 데이터 경로는 여기에서 끝낸다 |
| L3 | Gleam/BEAM: `RootSupervisor` 아래 network, FS, log, shell, control 서비스 | BEAM 프로세스/메일박스 | 타입 있는 명령·상태 메시지만 담당한다. 디바이스 레지스터, IRQ, hot-path 패킷 처리는 맡지 않는다 |

부팅과 데이터 흐름은 다음으로 고정한다.

```text
UEFI → L1 kernel → L2 init/driver domains → BEAM PID1 → os_init.beam → RootSupervisor

NIC/NVMe IRQ → L1 (ack/route only) → L2 Rust driver → bounded binary copy/ownership transfer
        → BEAM Port/NIF → Gleam actor mailbox
```

### 스케줄링·GC 경계

- 코어마다 L1 스케줄 가능 엔터티는 L2 worker 하나로 고정한다. BEAM scheduler는 해당 worker 안에서 코어 1개를 독점해, L1과 BEAM이 같은 runnable set을 경쟁하지 않게 한다.
- MVP는 `1 L2 worker : 1 BEAM scheduler : 1 physical/vCPU core`를 부팅 인자로 명시하고 CPU affinity/telemetry로 검증한다. BEAM의 자동 scheduler 개수와 L1 CPU migration은 끈다.
- RX/TX, NVMe completion, llama.cpp decode와 deadline이 있는 큐 처리는 L2 Rust에서 수행한다. L3에는 배치된 이벤트/상태만 전달한다.
- GC 지연은 L3 제어 평면의 허용 지연으로만 취급한다. L2 → BEAM 입력은 bounded queue와 high/low watermark를 쓰며, 꽉 차면 드라이버가 drop/flow-control/재시도 정책을 적용한다. ISR에서 BEAM heap을 만지지 않는다.
- 첫 구현은 안전한 복사(`Rust buffer → BEAM binary`)로 소유권을 단순화한다. zero-copy는 binary lifetime, GC pinning, backpressure를 증명한 뒤 별도 벤치마크로만 도입한다.

## 3. 현재 llm-os와의 차이 및 재사용

현재 `llm-os`는 `elixir_unikernel` 기반의 **Asterinas Linux ABI 커널 + 정적 링크된 `beam.smp` + Rustler NIF + llama.cpp**다. `/init`가 정적 BEAM을 실행하며, Bandit/Plug와 Elixir supervisor가 API·요청 큐를 담당한다. 즉 하나의 큰 신뢰 경계 안에서 Linux ABI와 정적 NIF를 이용하는 유니커널형 배치이지, Ring 3 드라이버/capability 마이크로커널은 아니다.

| 항목 | 현 구조 | 목표 M2 | 재사용 판단 |
|---|---|---|---|
| 커널/권한 | Asterinas framekernel, Linux ABI, 커널 드라이버 | 최소 L1, capability마다 MMIO/DMA/IRQ/IPC 권한 위임 | Asterinas/OSTD는 Rust OS API와 부팅·테스트 참고용. kernel을 그대로 기반으로 쓰면 목표 격리가 성립하지 않음 |
| 런타임 | 정적 musl `beam.smp` 하나 | L2가 런타임을 호스팅, L3은 Gleam 서비스 | OTP 정적 링크/릴리스 제작 노하우, init 순서, `beam.smp` 링크 검증 재사용 |
| 네이티브 연동 | Rustler NIF가 같은 `beam.smp`에 정적 링크 | L2 Port/NIF ABI로 권한 축소된 서비스 호출 | `native/llmos_nif`, Rust↔BEAM 메시지 계약, llama shim 재사용 가능. Rustler 자체가 새 런타임에서 가능한지는 PoC로 재검증 |
| 장치 I/O | Asterinas kernel 드라이버와 ext2/NVMe/virtio 경로 | L2 Rust NVMe/NIC 드라이버와 별도 FS/net 서비스 | virtio/QEMU boot scripts, failure log와 9003~9010 호환성 지식 재사용. 패치 코드는 L1에 이식하지 않음 |
| 스케줄링 | Asterinas가 thread placement를 이동하지 못함. ggml pool 생성 위치가 성능에 영향 | 코어별 고정 L2 worker와 1:1 BEAM scheduler 위임 | `9008`(APIC timer), `9009`(spare CPU)은 타이머/CPU 배치 회귀시험의 시드. 구현 재사용은 아님 |
| 모델 적재 | mmap + ext2/NVMe; 9010 readahead로 cold read 개선 | L2 block/FS가 model volume을 제공하고 llama worker가 읽음 | 모델 볼륨 형식, SHA256, warm-up, cold/warm 측정 harness 재사용 |
| 제어 평면 | Elixir `Engine`, `Router`, supervisor | Gleam actor + RootSupervisor | OpenAI API 계약, 상태/큐 semantics, chat test는 재사용; 구현 언어/OTP 라이브러리는 새로 작성 |

### 현재 성능 기준과 패치의 의미

NucBox G3/VirtualBox, Qwen2.5-0.5B Q4_K_M의 v0.2.0 기준은 2 thread 생성 **13.9 tok/s**, 모델 load 중앙값 **11.1 s**다. `9008`은 APIC periodic timer 설정 순서, `9009`는 timer vCPU를 피하는 배치, `9010`은 page-cache miss의 read-ahead다. 이들은 M2에서 “가져올 커널 패치”가 아니라, 각각 IRQ/timer 정확성·코어 pinning·cold storage read 회귀시험으로 전환할 관측 지식이다.

## 4. 후보 비교표 (오너 선택용)

평가 기준은 목표 구조 적합성(권한/드라이버 분리), Rust 경로, x86-64 QEMU 실험성, BEAM 호스팅 난이도, 기존 자산 활용이다. 기능의 존재는 채택 보증이 아니며, 각 후보는 아래 M2.1~M2.3 게이트에서 실제로 확인한다.

### 4.1 L1 / Rust OS 후보

| 후보 | 맞는 점 | 핵심 제약 | M2 적합도 | 판단 |
|---|---|---|---|---|
| **seL4 + Rust bindings/Microkit** | capability kernel, protection domain, IPC/IRQ 권한 모델이 목표와 일치. 공식 Rust root-task/Microkit runtime 존재 | kernel 본체는 C, Rust crate는 nightly·Git/path 의존. POSIX/BEAM 호스팅은 직접 조립 | **최상** | **권장**. 검증된 작은 L1과 Rust L2를 분리하는 현실적인 출발점 |
| Hubris | 약 2k LOC kernel, unprivileged driver, crash restart/message passing이 매우 잘 맞음 | 정적 task, 동적 alloc/task 생성 없음; MCU/embedded 중심이라 full BEAM/llama host 부적합 | 중간(설계 참고) | IRQ-driver 복구/메시징 패턴을 참고. 기반으로는 제외 |
| Redox | Rust microkernel와 userspace driver/scheme 생태계, Unix-like 기반 | 완성형 범용 OS 범위가 커서 최소 capability L1이라는 목표와 다름; 새 BEAM 호스트를 얹을 격리 이점 작음 | 중간 | POSIX 호환 경로가 최우선일 때만 후보. M2 1순위 아님 |
| Theseus | Rust 안전성/모듈성 연구, 흥미로운 recovery 설계 | 단일 주소 공간/언어 기반 격리 성격이라 Ring 3 capability driver 목표와 반대 | 낮음 | 연구 참고용 |
| Asterinas / OSTD framekernel | 현 저장소 자산·Linux ABI·Rust 경험을 즉시 활용, OSTD가 unsafe를 framework에 국한 | 같은 주소 공간의 framekernel이고 user-space driver/capability microkernel이 아님 | 중간(전환 전 기준선) | 현 제품 유지/성능 baseline으로 유지; M2 L1 채택은 제외 |

근거: [seL4 Rust 지원](https://docs.sel4.systems/projects/rust/index.html), [seL4 지원 구성](https://docs.sel4.systems/projects/rust/supported-configurations.html), [Hubris architecture](https://hubris.oxide.computer/), [Redox 개요](https://www.redox-os.org/), [Theseus](https://github.com/theseus-os/Theseus), [Asterinas framekernel](https://asterinas.github.io/).

### 4.2 경량 BEAM 및 Gleam 경로

| 후보 | 맞는 점 | 핵심 제약 | 권장 역할 |
|---|---|---|---|
| **AtomVM** | 작은 시스템용 minimal Erlang VM, Generic UNIX/MCU 등 포팅 사례. 초기 PID1·메일박스·Port 경계 PoC에 작음 | OTP/ERTS 완전 호환이 아니며 Gleam 의존 라이브러리/BIF가 그대로 돈다는 보장 없음 | **M2 부트스트랩 런타임**. AtomVM PID1과 단일 Gleam/Erlang smoke test까지만 성공 조건으로 둠 |
| **ERTS + musl 정적 링크** | 현재 정적 `beam.smp` 자산과 가장 연속적이며 full OTP/Gleam, supervisor, NIF 생태계를 유지 | 이미지/메모리/포팅 표면이 크고 최소 POSIX thread/file/socket 계층을 L2가 제공해야 함 | **정식 L3 목표 런타임**. AtomVM 성공 뒤 얇은 POSIX ABI 범위를 명세해 포팅 |
| Lumen / Firefly | Rust 기반 대체 BEAM이라는 연구 방향 | Firefly 저장소는 2024-06-10 archive; runtime 호환성/유지보수 위험 | 채택 제외, 아이디어 참고만 |
| Gleam (Erlang target) + `gleam_otp`/Erlang OTP interop | 정적 타입 메시지와 BEAM 프로세스 모델; Erlang target과 외부 Erlang/Elixir 호출 지원 | OS/driver API는 아님. 런타임 호환성과 OTP 라이브러리는 ERTS/AtomVM이 결정 | L3 서비스 언어. 경계 메시지 schema와 supervisor 정책을 Gleam type으로 고정 |

근거: [AtomVM 지원 플랫폼](https://github.com/atomvm/AtomVM), [Gleam Erlang target](https://gleam.run/documentation/gleam-toml-reference/), [Gleam 호환성](https://gleam.run/documentation/compatibility-reference/), [OTP supervision](https://www.erlang.org/docs/25/pdf/otp-system-documentation.pdf), [Firefly archive](https://github.com/GetFirefly/firefly).

### 4.3 권장 조합과 선택 게이트

1. **기본 선택:** seL4 Microkit + Rust L2 domains, AtomVM PID1 PoC, 이후 ERTS-musl + Gleam/OTP. 기존 Asterinas 이미지는 성능·API 기준선으로 유지한다.
2. **L1 Rust 절대 조건 게이트:** M2.1 착수 전에 오너가 (a) “검증된 C seL4 L1 + Rust L2”를 허용하거나 (b) “Rust `no_std` L1을 새로 구현” 중 하나를 명시한다. (b)는 현재 후보 중 즉시 채택할 것은 없고 일정/위험이 크게 달라진다.
3. **런타임 게이트:** AtomVM에서 목표 Gleam artifact와 supervisor에 필요한 BIF/stdlib가 통과하면 bootstrap에 사용한다. 하나라도 막히면 AtomVM에 호환층을 누적하지 않고, ERTS-musl 최소 POSIX로 바로 전환한다.

## 5. llama.cpp의 위치와 성능 보존 조건

llama.cpp는 **L2의 `llm-worker` Rust service**에 둔다. 모델 file capability, 필요한 block/FS endpoint, 큰 DMA/shared-memory buffer만 부여하고, L3에는 `Load`, `Generate`, `Cancel`, `TokenBatch`, `Ready`, `Fault` 같은 타입 있는 control-plane 메시지만 노출한다. llama.cpp C++ shim과 Rust FFI는 L2 안에 머물며 BEAM scheduler/NIF 호출 경로에서 token decode를 하지 않는다.

```text
Gleam LLM service --bounded request IPC--> L2 llm-worker (Rust + llama.cpp)
                                                   │
                              model-volume cap ────┼──> L2 block/FS service
                                                   └──> TokenBatch / metrics IPC → Gleam mailbox
```

2 thread **13.9 tok/s**와 load **11.1 s**를 유지 또는 개선하기 위한 전제는 다음과 같다.

- **동일 비교 조건:** 같은 Qwen2.5-0.5B Q4_K_M, GGUF revision/checksum, `llama.cpp` commit/build flags(AVX2/FMA/F16C/BMI2), context, prompt, temperature, thread=2, VM CPU model, cold/warm 정의를 사용한다. 신규 결과를 Linux/현재 Asterinas 수치와 섞지 않는다.
- **코어 소유권:** llm-worker와 ggml thread pool의 2개 thread를 고정된 두 CPU에 한 번만 만든다. BEAM scheduler, IRQ bottom-half, NIC worker는 이 CPU에서 빼거나 budget을 명시한다. 현재 9009가 드러낸 timer-vCPU starvation을 IRQ latency test로 막는다.
- **persistent pool:** 요청마다 thread를 만들지 않고 model 수명과 같은 llama/ggml pool을 유지한다. 현 Asterinas에서 thread 생성·배치가 tok/s를 붕괴시킨 원인과 동일한 회귀를 금지한다.
- **I/O 경로:** model volume은 page cache/mmap 또는 L2 pager의 실제 warm-up 뒤 `Ready`를 내보낸다. cold read throughput, page fault 수, queue depth, warmed first-token을 따로 기록한다. 9010의 교훈처럼 request 크기 개선을 cache-hot 수치로 주장하지 않는다.
- **메모리:** model mapping, KV cache, scratch, BEAM heap, driver RX buffers를 별도 계정하고 headroom을 예약한다. 모델 page를 불필요하게 BEAM binary로 복사하지 않는다.
- **IPC:** token마다 actor message를 보내지 않고 token batch 또는 time-slice batch로 보낸다. queue depth/drop/cancel latency를 계측한다. L3 GC pause가 decode deadline을 침범하면 L2가 계속 진행하고 batch만 늦게 소비한다.
- **통과선:** 동일 벤치의 중앙값에서 생성 ≥13.9 tok/s, cold model-ready ≤11.1 s를 5회 이상 재현하고, p99 IRQ-to-L2 wakeup·first-token·RSS/allocator 값도 같이 공개한다. 하드웨어/VM이 바뀌면 절대값 대신 현 기준선과 동일 환경의 A/B 비율을 먼저 낸다.

## 6. M2 단계별 마일스톤과 검증 기준

각 단계는 이전 단계 결과물 위에서만 진행한다. 실패도 측정값·로그·재현 명령을 남기면 유효한 완료이며, 다음 단계의 설계 결정을 갱신한다.

| 단계 | 산출물/범위 | 완료 기준(자동 또는 재현 가능) | 차단 시 결정 |
|---|---|---|---|
| M2.0 기준선 고정 | 현 v0.2.0 이미지·모델·QEMU 명령·perf harness manifest | 0.5B, 2 thread의 load/tok/s 5회 중앙값과 host/guest version을 `docs/gates` 형식으로 저장 | 수치가 재현되지 않으면 이식 시작 금지; 환경 차이를 먼저 설명 |
| M2.1 L1 선택/부팅 | seL4 Microkit(기본) 또는 오너 승인 Rust-L1, UEFI/QEMU image | QEMU serial에 L1 version, MMU on, root domain start를 출력하고 종료 코드 0. 이미지 hash/실행 명령 보존 | Rust L1 절대 조건이면 seL4 진행 중지 및 새 프로젝트 승인 요청 |
| M2.2 capability/IPC | init, log, timer domains와 capability manifest | 권한 없는 domain의 MMIO map/IRQ bind 요청이 거부되고, 허가 domain의 ping-pong IPC 10,000회가 순서·payload hash 오류 0 | capability 모델이 driver 권한을 표현 못 하면 L1 후보 재검토 |
| M2.3 AtomVM PID1 | L2 Rust host에서 AtomVM, `os_init` PID1 및 하나의 mailbox worker | `kernel → L2 → AtomVM PID1 → os_init` 부팅 순서가 로그로 확인되고, ping 요청/응답 1,000회 손실 0 | 요구 Gleam artifact/BIF 실패 시 AtomVM 확장 금지, ERTS-musl spike로 전환 |
| M2.4 Gleam RootSupervisor | `RootSupervisor`와 log/shell/mock net 서비스 | 의도적으로 mock-net actor를 crash시켜 supervisor가 정해진 restart policy로 복구; 다른 actor ping이 계속 성공. crash/restart counter와 max-restart 동작을 검사 | OTP semantics 부족이면 ERTS-musl을 정식 런타임으로 승격 |
| M2.5 user-space virtio-net | 별도 Rust NIC domain, IRQ cap, bounded RX/TX queue, HTTP echo | guest 밖 `curl` 1,000회 중 HTTP 200 100%, NIC domain을 강제 종료 후 supervisor/driver manager가 재시작하고 다시 200. IRQ가 kernel에 driver logic을 실행하지 않음을 trace로 확인 | packet loss/latency가 GC와 결합되면 L2 batching/backpressure부터 수정 |
| M2.6 storage/NVMe와 파일 서비스 | user-space block/NVMe (QEMU virtio-blk부터, NVMe는 후속), read-only model-volume service | cold/warm sequential read와 random read를 기록하고 checksum 통과. driver 재시작 중 I/O error가 L3에 타입 있는 오류로 전달 | NVMe는 virtio-blk 기준선보다 먼저 최적화하지 않음 |
| M2.7 ERTS-musl 정식화 | 최소 POSIX shim 위 정적 ERTS, Gleam artifact, Port/NIF ABI 문서 | `beam.smp` PID1 → `os_init` → Gleam RootSupervisor, M2.4 crash recovery와 M2.5 HTTP가 같은 image에서 통과 | AtomVM을 production runtime으로 고정하지 않음; 필요한 POSIX surface를 trace로 축소 |
| M2.8 LLM serving 이식 | L2 llm-worker, model-volume, Gleam API/control service | `/healthz`, OpenAI-compatible smoke, cancel, queue-full, 5회 성능 gate(위 5절) 통과. L2 worker crash가 kernel/RootSupervisor 전체를 죽이지 않는 데모 | 성능 미달이면 API/BEAM 최적화 전에 affinity, thread pool, I/O profile, memory accounting을 비교 |

### 최소 데모 순서

1. QEMU에서 Rust L1 boot
2. AtomVM PID1와 `os_init`
3. Gleam `RootSupervisor`
4. 서비스 crash → 자동 복구
5. 유저 공간 virtio-net → HTTP 응답
6. storage/ERTS 정식화
7. 마지막으로 llama.cpp/LLM serving

LLM 이식 전에 네트워크와 복구를 끝내는 이유는, 현재 정적 NIF 성공이 driver isolation·capability·이중 scheduler·GC 지연을 검증한 것은 아니기 때문이다.

## 7. 인터페이스 초안과 관측 항목

초기에는 메시지 버전을 포함해 ABI를 좁게 유지한다. Gleam type은 이 schema를 표현하고, Rust 측은 검증된 wire format으로 변환한다.

| 경계 | 요청 | 응답/이벤트 | 필수 관측 |
|---|---|---|---|
| L3 ↔ L2 net | `Listen`, `Send`, `SetBackpressure` | `Accepted`, `RxBatch`, `NetFault` | queue depth, drops, IRQ→wake latency, restart count |
| L3 ↔ L2 storage | `OpenReadOnly`, `ReadAt`, `Prefetch` | `Data`, `Eof`, `IoFault` | bytes/s cold/warm, checksum, p99 read latency |
| L3 ↔ L2 llm | `Load`, `Generate`, `Cancel` | `Ready`, `TokenBatch`, `Done`, `LlmFault` | load time, tok/s, TTFT, queue wait, RSS, cancellation latency |

보안 경계상 L3 메시지에는 raw physical address, MMIO offset, DMA descriptor를 넣지 않는다. L2 driver capability는 부팅 manifest에서만 발급하고, 로그에는 secret/API key/model private path를 기록하지 않는다.

## 8. 명시적 비목표와 위험

- M2는 일반 POSIX OS, package manager, 동적 driver loading, GPU, distributed BEAM, hot-code upgrade를 목표로 하지 않는다.
- `seL4 + Rust`는 Rust kernel이라는 표현을 만족하지 않는다. 이 차이를 문서/PR 제목에서 숨기지 않는다.
- AtomVM은 빠른 부팅 PoC이지 full OTP 호환성의 가정이 아니다.
- user-space NVMe는 virtio-net보다 어렵고, QEMU virtio-blk 기준선을 먼저 만들어 원인을 분리한다.
- 13.9 tok/s/11.1s는 특정 VirtualBox/NucBox G3 및 0.5B 모델 기준이다. 다른 host, QEMU/KVM, 7B 결과에 그대로 약속하지 않는다.

## 9. PR 체크리스트

- [ ] 오너가 L1 선택 게이트(seL4의 C kernel 허용 여부)를 결정
- [ ] M2.0 기준 벤치 manifest와 새 architecture gate 문서 위치를 합의
- [ ] AtomVM compatibility smoke artifact(정확한 Gleam/OTP 의존 목록)를 합의
- [ ] capability manifest와 L2↔L3 message versioning 소유자를 지정
- [ ] M2.8 이전에는 llama.cpp 기능/성능 주장 또는 코드 이식을 시작하지 않음
