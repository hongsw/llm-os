# 아래 층 후보 4: Tyn 위에 llm-os 올리기 (실측)

2026-12-19에 llm-os의 아래 층(전원을 넣고 BEAM이 뜨기까지 하드웨어를 맡는 부분)을 네 가지로 모두 해 보고 비교하기로 했다. 네 후보는 ① linux-min([no-asterinas.md](no-asterinas.md)), ② Asterinas(지금 기본), ③ Nerves(x86_64), ④ Tyn이다. 이 문서는 ④ Tyn을 맡는다. 위 층(app/의 Elixir 앱, OpenAI 호환 API, 정적 NIF llama.cpp, 0.5B 모델)은 손대지 않았다. **기본 커널은 그대로 Asterinas다.**

- Tyn: <https://github.com/tyn-os/kernel>, 커밋 `8353f677`([포럼 소개 글](https://erlangforums.com/t/tyn-a-rust-microkernel-that-runs-beam-on-bare-metal-no-linux/5577)). Rust로 쓴 multiboot1 커널(약 1.3만 줄)이다. 리눅스 시스템 콜 약 50개를 흉내 내고, 정적 musl ELF 하나(`beam.smp`)를 커널에 넣어(`include_bytes!`) ring 3에서 돌린다. 파일은 읽기 전용 cpio 하나에서 나온다.
- 라이선스는 README에 "MIT OR Apache-2.0"이라고 적혀 있지만 저장소에 LICENSE 파일은 없다. 소스는 저장소에 넣지 않았다. [`scripts/build-tyn.sh`](../scripts/build-tyn.sh)가 고정 커밋을 받아 [`builder/tyn/*.patch`](../builder/tyn/)를 적용한다. NOTICE에 적었다.

## 결론

- **0.5B 채팅이 Tyn 위에서 돈다.** 우리 `beam.smp`(정적 NIF + llama.cpp)를 그대로 넣었고, 커널 패치 3개로 부팅→`/healthz`→첫 토큰까지 간다. 비스트리밍 3턴 대화에서 이전 턴을 기억해 정답을 냈다(실측).
  - 첫 토큰은 QEMU 시작부터 중앙값 **10.24초**다(번갈아 돌린 3회. Tyn 11회 전체로는 10.21초). 같은 시간대의 linux-min은 3.42초, Asterinas는 4.72초다. 표는 아래 3절에 있다.
- **하지만 서비스로 쓸 수준은 아니다.** 막힌 곳은 모두 Tyn 쪽이고, 위 층을 크게 바꿔 우회하지 않았다.
  1. **선점이 없다.** 사용자 코드는 시스템 콜을 부를 때만 스레드가 바뀐다. 그래서 llama 스레드를 2개로 두면 ggml 배리어 스핀이 서로를 기다리며 멈춘다. **`llmos.threads=1`로만 된다.**
  2. **HTTP 연결이 몇 개~몇십 개 뒤에 멈춘다.** 순차 요청 8~10개에서 BEAM 전체가 응답하지 않게 됐다. 손대지 않은 Tyn 데모도 156번째에서 같은 식으로 멈췄다. SSE 스트리밍은 첫 조각 한두 개 뒤에 멈춘다. 원인은 찾지 못했다.
  3. **메모리를 돌려주지 않는다.** mmap은 단순 증가(bump) 할당이고 munmap은 아무 일도 하지 않는다. 파일 mmap도 없다(fd를 무시하고 0으로 채운 익명 메모리를 준다). 그래서 모델을 `llmos.load=read`로 한 번 더 복사한다. 게스트가 쓴 것은 전부 회수할 수 없다. 호스트 QEMU RSS는 약 **2.0 GiB**다(같은 시간대 linux-min 회수 불가 약 330 MB, Asterinas 약 725 MB).
  4. **Flutter는 안 된다.** exec·fork가 없어 `flutter_fb`를 별도 프로세스로 띄울 수 없다. 프레임버퍼·입력 드라이버도 없다.
- 평가: Tyn은 "BEAM을 리눅스 없이 맨몸 하드웨어에서 띄운다"는 데모로는 성립한다. llm-os 아래 층으로 쓰려면 선점 스케줄러, 네트워크 안정화, 메모리 회수, 파일 mmap, 블록 장치, 프로세스 실행이 필요하다. 하나하나가 커널 기능 단위의 일이다. 지금은 ①·②의 대안이 되지 못한다.

## 1. 무엇이 되고 무엇이 안 되나

| 항목 | 결과 | 근거 |
|---|---|---|
| 부팅(BIOS, multiboot1, QEMU `-kernel`) | **됨**. 단 AMD 호스트에서는 패치 1이 있어야 한다 | 실측. 패치 없는 Tyn은 첫 타이머 인터럽트에서 #GP(0x30) |
| 우리 `beam.smp`(정적 musl, 2 MiB에 링크, x86-64-v3) | **됨**. 패치 2(주소 범위)·3(AVX 상태 저장)이 필요 | 실측 |
| 정적 NIF(llmos_nif + llama.cpp) | **됨**. 모델 로드·생성 정상 | 실측. 0.5B 생성 16~27 tok/s |
| 스레드(BEAM 스케줄러 2개 + dirty, llama 스레드) | **부분**. 스레드는 만들어지고 SMP 2코어에서 돈다. 선점이 없어 llama 스레드 2개는 멈춤 | 실측. `llmos.threads=1`이면 됨. 2이면 모델 워밍업에서 멈춤(시도한 모든 회) |
| 파일: 릴리스·모델 | **됨(읽기 전용 cpio)**. 블록 장치·쓰기 없음 | 실측. 모델은 cpio에 넣고 `read`로 다시 복사 |
| 파일 mmap(`llmos.load=mmap`, 기본값) | **안 됨**. fd를 무시하고 0으로 채운 메모리를 준다 | 소스(`sys_mmap`) |
| `/proc/meminfo`, `/proc/self/*`, `/sys` | **없음**. 앱의 메모리·가동 시간 필드가 비어 나온다 | 실측(ENOENT), 시스템 콜 25(mremap)·99(sysinfo) 미구현 |
| 네트워크(virtio-net, smoltcp, DHCP) | **됨, 불안정**. `/healthz`·`/v1/chat/completions` 응답 정상. 연결 수십 개 안에 멈춤 | 실측. 아래 3절 |
| SSE 스트리밍(`stream: true`) | **안 됨**. 첫 조각 1~2개 뒤 BEAM 전체 정지 | 실측 2회 |
| `interactive` 코드 로딩 | **안 됨**. 시작 중 `undef maps:without`. `embedded`로 우회 | 실측. 원인 미확인 |
| 메모리 회수 | **없음**. munmap·brk 축소가 반영되지 않는다 | 소스, 실측(mmap 누적 1519 MiB) |
| Flutter 화면 | **안 됨** | 4절 |
| VirtualBox(NucBoxG3 구성 3072 MB, 2 vCPU) | **시도하지 않음** | 4절 |

## 2. 무엇을 바꿨나

### 위 층

위 층은 바꾸지 않았다. Tyn에는 `/init`이 없으므로, elixir_unikernel의 `/init`이 만들던 `beam.smp` 인자와 환경 변수를 이미지 안의 `tyn_argv`·`tyn_env` 파일로 만들어 넣었다(`build-tyn.sh`). 이 파일은 커널 패치 2가 읽는다. 다른 점은 두 가지다.

- `-MIscs 128`: ERTS가 리터럴용으로 1 GiB 주소 공간을 미리 잡는다(super carrier). Tyn의 bump mmap은 이것을 실제 메모리처럼 소비해서 llama.cpp의 435 MB 할당이 실패했다. 128 MiB로 줄였다. 실측으로 리슨 시점 주소 공간 최고점이 약 2.17 GiB에서 1.14 GiB로 내려갔다.
- 코드 로딩 `-mode embedded`(기본은 `interactive`): 1절 표 참고.

스크립트 쪽은 이렇게 바꿨다.

- `scripts/run.sh`는 `KERNEL=tyn`이면 `run-tyn.sh`로 넘긴다.
- `run-tyn.sh`는 `llmos.load=read llmos.threads=1`을 기본으로 붙인다. 호출자가 준 값이 먼저 오므로 호출자가 덮어쓸 수 있다.
- `chat-test.py`에 `STREAM=0`(비스트리밍 확인)을 더했다.
- `kernel-compare.sh`가 기다리는 문자열을 고쳤다. 지금 앱은 `LLMOS selftest     done`처럼 공백을 맞춰 찍는다. 그래서 `LLMOS selftest done`과 맞지 않아 매번 시간 제한(240초)까지 기다렸고 `done`·메모리 값이 비었다. `selftest +done`으로 바꿨다.

### Tyn 패치 3개 (`builder/tyn/`)

1. **`0001` SYSRET 셀렉터.** `STAR[63:48]`이 `0x28`이었다. AMD CPU의 SYSRET은 SS 셀렉터에 RPL 3을 넣지 않는다. 그래서 ring 3의 SS가 0x30으로 남고, 다음 인터럽트의 `iretq`가 #GP(0x30)를 낸다. `0x2B`로 바꿨다. Intel에서는 문제가 드러나지 않았을 것으로 본다(추정). 손대지 않은 Tyn 데모도 이 패치가 있어야 이 호스트(Ryzen 5 7600)에서 떴다.
2. **`0002` 메모리 배치와 이미지 형식.**
   - 사용자 영역을 2 MiB부터로 넓혔다. 우리 `beam.smp`가 0x200000에 링크돼 있어서다.
   - mmap 영역을 1~3 GiB로 넓혔다. 원래 크기로는 0.5B 모델도 들어가지 않는다. 그래서 게스트가 **4 GiB 아래에 3072 MiB**를 가져야 하고, `-machine pc`를 쓴다.
   - 큰 cpio 모듈은 복사하지 않고 제자리에서 쓴다.
   - virtio DMA 영역을 `.bss` 안으로 옮겼다. QEMU는 모듈을 multiboot 헤더의 `bss_end` 바로 뒤에 올리는데, 원래 DMA 영역이 그 자리에 있었다.
   - 커널 명령줄을 `KERNEL_CMDLINE`으로 넘긴다.
   - `tyn_argv`/`tyn_env`를 읽는다.
   - 절대 경로의 `..`를 정규화한다. 이게 없으면 `/rel/lib/../releases`가 ENOENT다.
   - 부팅 완료 표시 `LLMOS listening`을 추가했다.
3. **`0003` AVX 상태 저장.** 우리 `beam.smp`는 x86-64-v3(AVX2)로 빌드돼 있다. Tyn은 FXSAVE만 했고 XCR0도 켜지 않아서 `vxorps`에서 #UD가 났다. CR4.OSXSAVE와 XCR0=7(x87|SSE|AVX)을 켜고, 문맥 전환을 XSAVE/XRSTOR로 바꿨다(AP 포함).

## 3. 실측 (linux-builder, 0.5B)

### 환경

- 호스트: linux-builder(Ryzen 5 7600, RAM 30 GB 공유), KVM, QEMU 10.0.13(`llmos-qemu` 컨테이너).
- 모델: Qwen2.5-0.5B-Instruct Q4_K_M(491,400,032 B).
- 이미지: 이 브랜치의 `build-tyn.sh`, 같은 릴리스(`beam.smp` 24,885,840 B).
- 시각은 **QEMU 시작부터 호스트 초**다. 펌웨어(SeaBIOS)가 포함되고, [no-asterinas.md](no-asterinas.md)와 같은 기준이다.
  - 첫 토큰은 부팅 직후 selftest(41토큰 프롬프트)의 `LLMOS first_token`이다.
  - `/healthz`는 호스트에서 0.05초마다 `curl`로 두드려 처음 200을 받은 때다.
  - 측정 스크립트는 [`scripts/tyn-measure.sh`](../scripts/tyn-measure.sh)다.
- Tyn과 비교 대상은 설정이 같지 않다. 이 차이는 Tyn 쪽 제약에서 나온 것이다.

| | Tyn | linux-min / Asterinas |
|---|---|---|
| 게스트 메모리 | 3072 MiB, `-machine pc` | 2 GB |
| 모델 전달 | cpio에 포함, `read`로 복사 | ext2 볼륨(NVMe), mmap |
| llama 스레드 | 1 | 2 |

- 공용 장비라 부하가 흔들린다. 그래서 묶음 A에서는 Tyn → linux-min → Asterinas를 한 번씩 번갈아 3바퀴 돌렸다(2026-12-20 00:39~00:41).
  - linux-min·Asterinas는 `kernel-compare.sh`로 돌렸고, 같은 initramfs(27,779,838 B)와 모델 볼륨(ext2, NVMe)을 썼다.
  - 이 파일들은 linux-min 작업(PR #37) 디렉터리에서 가져왔고, 위 층은 Tyn 쪽과 같은 OTP 29·Elixir 1.20.4 앱이다.
  - Tyn은 그 앞에 5회, 뒤에 채팅 확인 3회를 더 돌렸다(load average 8~14).

### 부팅→준비→첫 토큰

같은 시간대에 번갈아 돌린 3회(묶음 A, load average 8~12)와, Tyn만 돌린 것을 합친 11회를 적는다. 값은 중앙값이고, 괄호 안은 범위다.

| | `/healthz` 200 | 모델 준비(`model_ready`) | **첫 토큰** | 생성 속도 |
|---|---:|---:|---:|---:|
| ④ Tyn, 묶음 A 3회 | 7.48 s (7.06~7.53) | 9.51 s (9.18~10.28) | **10.24 s** (9.89~10.97) | 23.7~27.3 tok/s (스레드 1) |
| ④ Tyn, 전체 11회 | 7.31 s (6.55~10.92) | 9.36 s (8.50~14.50) | **10.21 s** (9.21~15.52) | 16.0~27.3 tok/s |
| ① linux-min, 묶음 A 3회 | 재지 않음 | 3.10 s (2.93~3.62) | **3.42 s** (3.20~3.95) | 46.98 tok/s (마지막 회, 스레드 2) |
| ② Asterinas, 묶음 A 3회 | 재지 않음 | 4.32 s (4.14~4.44) | **4.72 s** (4.45~4.77) | 43.72 tok/s (마지막 회, 스레드 2) |

Tyn 한 회(채팅 확인 회차)의 시리얼 로그로 시간이 어디에 드는지 나누면 이렇다.

| 구간 | 시각 | 걸린 시간 |
|---|---:|---:|
| QEMU 시작 → Tyn 첫 출력 (SeaBIOS·iPXE ROM, 530 MB 모듈 적재 포함) | 1.82 s | 1.82 s |
| → 커널 초기화 끝, `beam.smp` ring 3 진입 (virtio-net 초기화 약 0.8 s) | 2.83 s | 1.01 s |
| → 앱 시작(`LLMOS starting`) | 7.11 s | **4.28 s** |
| → 리슨(`LLMOS listening`) | 7.16 s | 0.05 s |
| → 모델 준비(`load_ms=2161`) | 9.30 s | 2.14 s |
| → 첫 토큰 | 10.05 s | 0.74 s |

linux-min은 앱 시작이 QEMU 시작 후 약 2.8초다. Tyn이 7초대로 늦은 것은 대부분 BEAM 부팅 구간(4.3초)이다. 이 구간에 커널이 시리얼로 디버그 줄 약 1,900개(`[vfs]`·`[open ENOENT]`·futex 등)를 찍는다. 시스템 콜 흉내와 이 출력이 느린 원인일 것으로 본다(추정, 따로 재지 않음). 모델 로드(`load_ms`)는 Tyn이 2161 ms다(`read`로 복사). 같은 묶음 마지막 회의 linux-min은 1551 ms(mmap), Asterinas는 2343 ms였다. 큰 차이는 아니다.

- 모델 준비→첫 토큰은 프롬프트 41토큰 처리 시간이다. Tyn은 약 0.7초, linux-min·Asterinas는 약 0.3~0.4초다.
- 생성 속도는 Tyn이 절반쯤이다. 스레드를 1개만 쓸 수 있기 때문이다(1절).

### 메모리

| | 게스트 메모리 | 사용량 / 회수 불가 (게스트 기준) | mmap 누적 | 호스트 QEMU RSS 최고치 |
|---|---:|---:|---:|---:|
| ④ Tyn (11회) | 3072 MiB | 측정 불가(`/proc/meminfo` 없음). 해제가 없으므로 **쓴 것 전부가 회수 불가** | **1519 MiB**(매회 같음) | **2040~2066 MiB** |
| ① linux-min, 묶음 A 3회 | 2 GB | 736~745 / **328~336 MB** | — | 853~861 MB |
| ② Asterinas, 묶음 A 3회 | 2 GB | 724~726 / **724~726 MB** | — | 831~833 MB |

linux-min·Asterinas 값은 `selftest done` 직전의 `LLMOS mem` 줄에서 뽑았다(`kernel-compare.sh`). 이번 값은 no-asterinas.md의 304 / 696 MB보다 20~30 MB 크다. 그때와 initramfs 빌드가 다르므로(15,991,808 B vs 27,779,838 B) 그 차이로 본다(추정).

Tyn은 메모리를 해제하지 않는다. 그래서 게스트가 한 번 쓴 것은 모두 회수할 수 없다. 게스트 안에 `/proc/meminfo`가 없으므로 linux-min·Asterinas와 같은 "MemTotal−MemAvailable" 값은 낼 수 없다. 그 대신 두 값을 적는다.

- mmap 누적: 커널 변수 `MMAP_NEXT`를 QEMU 모니터로 읽었다.
- 호스트 QEMU RSS 최고치.

내역은 이렇다.

- cpio 모듈 505 MiB(모델 469 MiB 포함)가 그대로 메모리에 남는다.
- `read`로 모델을 다시 복사한 약 435 MB가 mmap 누적에 들어 있다.
- 나머지는 ERTS 캐리어와 KV 캐시다.

모델이 메모리에 두 번 있는 셈이다. 파일 mmap이 되면 한 벌로 줄어든다(추정).

### 채팅 정답 여부 (0.5B)

`CHAT=1 STREAM=0 scripts/tyn-measure.sh`로 부팅할 때마다 `chat-test.py`의 3턴 대화를 비스트리밍으로 보냈다. 1턴에서 이름과 숫자를 알려 주고 3턴에서 다시 묻는다.

| 회차 | 결과 | 3턴 답 |
|---|---|---|
| 9 | **통과** | "Your name is Dana and your favourite number is 7391." |
| 10 | **실패**: 응답 없음(180초 시간 제한). 몇 번째 턴에서 멈췄는지는 출력 버퍼 때문에 남지 않았다(이후 `python3 -u`로 고침) | — |
| 11 | **통과** | 같은 답 |
| (앞선 시험 회) | 통과 1회, 멈춤 1회 | 같은 답 |

- 응답이 온 대화는 모두 정답이었다.
- 2·3턴에서 KV 캐시 재사용(reused 97·179토큰)도 리눅스·Asterinas와 같이 동작했다.
- 단발 질문 "What is the capital of France?"에는 "Paris."라고 답했다(0.44초).
- 실패는 모두 연결이 멈춘 경우였다(아래 안정성).

### 안정성

- 순차 비스트리밍 채팅("1+1은?" 류, 매번 새 연결): 30회 중 8회, 30회 중 10회 응답 뒤 멈췄다. 응답한 것은 모두 정답이었다.
- 순차 `/healthz`: 300회 중 8회 뒤 멈췄다.
- 손대지 않은 Tyn 데모(패치 1만 적용, q35 2560M)의 `/health`: 300회 중 156회 뒤 멈췄다.
- 멈춘 뒤 두 vCPU는 모두 `sys_epoll_wait` 안의 직렬 포트 확인 루프에 있다(QEMU 모니터 `info registers`, RIP 0xf00534e).
- DMA 영역은 40 KB만 썼으므로 넘친 것은 아니다.
- Tyn의 소켓 표(최대 256, 리스너 풀 64)에서 연결이 반납되지 않는다는 가설을 세웠지만 확인하지 못했다. 우리 앱은 리스너가 하나뿐이라 8회 만에 멈추는 이유도 설명되지 않는다. **원인 미확인.**

### 이미지 크기

| | Tyn | linux-min | Asterinas |
|---|---:|---:|---:|
| 커널 | 36,169,760 B (디버그 정보 포함). strip하면 **25,323,536 B**이고, 이 중 24,885,840 B가 커널에 넣은 `beam.smp` | 3,150,848 B (bzImage) | 6,078,120 B |
| 커널 자체만 | 약 0.44 MB (strip 값 − `beam.smp`, 계산값) | | |
| 나머지 | cpio 529,903,616 B (모델 491,400,032 B 포함, 모델을 빼면 약 38 MB). gzip하면 493,033,401 B | initramfs 27,779,838 B(gzip) + 모델 볼륨 | 같음 |

Tyn 쪽 "나머지"는 압축하지 않은 크기다. Tyn은 압축된 모듈을 풀지 못하므로 모델을 뺀 cpio(약 38 MB)를 그대로 싣는다. linux-min은 같은 내용이 gzip으로 약 28 MB다.

## 4. Flutter와 VirtualBox

- **Flutter: 안 된다(시도하지 않음, 이유는 구조).**
  - 지금 GUI는 `flutter_fb` 임베더를 BEAM이 Port로 띄우는 **별도 프로세스**다(PR #33).
  - Tyn에는 `fork`/`execve`가 없다. 프로세스는 커널에 넣은 `beam.smp` 하나뿐이다.
  - 프레임버퍼(`/dev/fb0`), DRM, evdev 입력 드라이버도 없다.
  - 되게 하려면 셋 중 하나가 필요하다. 커널에 프로세스 실행을 넣거나, 임베더를 NIF로 BEAM 안에 넣거나(위 층 대수술), 커널에 화면·입력을 넣는 것이다.
- **VirtualBox(NucBoxG3 구성 3072 MB, 2 vCPU): 시도하지 않았다.**
  - 3072 MB는 패치 2의 배치(4 GiB 아래 3 GiB)에 맞는다. 메모리 크기는 문제가 아니다.
  - 막히는 곳은 두 가지다. 하나는 네트워크 장치다. Tyn 문서와 스크립트는 모두 virtio-net을 `disable-legacy=on`(modern 전용)으로 띄우고, 이 브랜치도 그 설정으로만 확인했다. VirtualBox의 virtio-net은 legacy 장치이므로 Tyn 드라이버가 붙지 않을 가능성이 높다(추정, 미확인). VirtualBox 기본 랜(e1000 계열)용 드라이버는 Tyn에 없다. 다른 하나는 VirtualBox에 QEMU `-kernel` 같은 multiboot 직접 부팅이 없다는 점이다. 그래서 GRUB 디스크 이미지가 필요하다(Tyn에 `build-disk.sh`가 있다).
  - 이 두 가지는 Tyn 드라이버 작업이고, 현재의 연결 정지 문제가 먼저라고 판단했다.

## 5. 네 후보 중 Tyn의 자리

| 기준 | ② Asterinas(기본) | ① linux-min | ④ Tyn |
|---|---|---|---|
| 지금 위 층 그대로 | 됨 | 됨, 수정 0 | **커널 패치 3개 + 인자 2개로 됨**. 스레드 1, `read` 로드, embedded 모드 |
| 첫 토큰(이번 묶음 중앙값) | 4.72 s | 3.42 s | 10.24 s |
| 회수 불가 메모리, 0.5B | 724~726 MB | 328~336 MB | **전부**(QEMU RSS 약 2.0 GiB) |
| 연결 안정성 | 문제 없음 | 문제 없음 | 수십 연결 안에 정지 |
| SSE 스트리밍 | 됨 | 됨 | 안 됨 |
| Flutter | 됨(패치 2개) | 됨(패치 0) | 안 됨 |
| 커널 언어 | Rust | C | Rust |
| 규모 | 여러 기여자가 있는 오픈소스 | 리눅스 메인라인 | 개인 취미 규모, LICENSE 파일 없음 |

같은 "Rust 커널" 장점을 원한다면 지금은 Asterinas가 훨씬 앞서 있다.

## 재현

linux-builder 같은 x86-64 리눅스 + KVM 호스트에서 실행한다.

```sh
scripts/build.sh release                      # build/rootfs (기존과 같음)
scripts/fetch-model.sh 0.5b                   # build/models/*.gguf
scripts/build-tyn.sh                          # build/tyn/{tyn-kernel,module.cpio}
KERNEL=tyn scripts/run.sh                     # 대화형: http://127.0.0.1:18080
HTTP_PORT=18491 scripts/tyn-measure.sh 5      # 5회 측정
CHAT=1 STREAM=0 scripts/tyn-measure.sh 1      # 비스트리밍 3턴 채팅 확인
```

Rust 툴체인은 Tyn의 `rust-toolchain.toml`(nightly-2026-06-01)을 rustup이 받는다.
