# llm-os 아래 층 네 방식 비교: linux-min, Asterinas, Nerves, Tyn

작성 2026-12-20. **이 문서는 새로 잰 값이 없다.** 이미 있는 문서와 PR의 숫자를 한곳에 모으고, 각 숫자가 어떤 조건에서 나왔는지 같이 적었다. 코드와 기본 커널은 바꾸지 않았다. 어느 것을 기본으로 할지는 주인이 정한다.

2026-12-19 주인 결정은 "아래 층 네 가지를 모두 해 보고 비교한다"였다: ① linux-min, ② Asterinas(지금 main의 기본), ③ Nerves(x86_64), ④ Tyn. 위 층(`app/`의 Elixir 앱, OpenAI 호환 API, llama.cpp NIF, Qwen2.5-0.5B Q4_K_M)은 네 방식 모두 그대로 썼다.

## 출처

| 기호 | 문서 | PR | 상태(2026-12-20) | 다루는 방식 |
|---|---|---|---|---|
| [NA] | [no-asterinas.md](no-asterinas.md) | #36 | 머지됨 | ① ② (+ 참조 리눅스 6.1) |
| [MEM] | [asterinas-memory.md](asterinas-memory.md) | #31 | 머지됨 | ② 메모리 원인 |
| [VB] | [virtualbox.md](virtualbox.md), [flutter-ui.md](flutter-ui.md) | #33 등 | 머지됨 | ② VirtualBox·Flutter |
| [LM] | [virtualbox.md의 linux-min 절](https://github.com/hongsw/llm-os/blob/linux-min-default/docs/virtualbox.md#linux-min-the-default-kernel-2026-12-19), [n100-baremetal.md](https://github.com/hongsw/llm-os/blob/linux-min-default/docs/n100-baremetal.md) | #37 | **draft**, 열림 | ① 기본 전환, VirtualBox |
| [NV] | [base-nerves.md](https://github.com/hongsw/llm-os/blob/docs/base-nerves/docs/base-nerves.md) | #39 | 열림 | ③ (+ 같은 시간대 ① ②) |
| [TY] | [base-tyn.md](https://github.com/hongsw/llm-os/blob/docs/base-tyn/docs/base-tyn.md) | #40 | 열림 | ④ (+ 같은 시간대 ① ②) |

#37·#39·#40은 아직 머지되지 않았다. 그 PR의 숫자는 리뷰 중에 바뀔 수 있다.

표시 규칙은 출처 문서와 같다. **실측**은 그 문서에서 돌려 본 값, **추정**은 문서·소스만 보고 판단한 값, **미확인**은 확인하지 못한 것이다. 표 칸에 출처 기호를 붙였다.

## 1. 측정 묶음: 섞어 비교하면 안 되는 이유

모든 QEMU 값은 linux-builder(Ryzen 5 7600, RAM 30 GB, 다른 작업과 공유)에서 KVM으로 쟀다. 공용 장비라 호스트 부하에 따라 **같은 커널의 첫 토큰이 묶음 사이에 2배 넘게 달라진다**(Asterinas 4.41 s ↔ 10.21 s, [NA]). 그래서 시간은 **같은 묶음 안에서만** 비교한다. 메모리 값은 부하에 흔들리지 않았다(같은 설정 반복 차이 수 MB, [NA][MEM]). 다만 initramfs 빌드가 바뀌면 20~30 MB 달라진다([TY]).

| 묶음 | 출처 | 언제 | 호스트 부하(load avg) | 게스트 | 방식 | 같은 조건? |
|---|---|---|---|---|---|---|
| Q1 | [NA] 묶음 1 | 2026-12-19 | 6~7 | 2 GB, 2 vCPU, `-kernel`, 모델 NVMe·mmap, initramfs 15,991,808 B | ① ② | 같은 initramfs·모델, 3회씩 |
| Q2 | [NA] 묶음 2 | 2026-12-19 | 19~20 | 같음(리눅스 쪽 모델 virtio) | ① ② | 5회씩 |
| Q3 | [NV] 2절 | 2026-12-19 | 11~16 | 2 GB, 2 vCPU. ①②는 `-kernel`, ③은 **디스크의 GRUB로 부팅** | ① ② ③ | 같은 시간대, 같은 모델 볼륨. 부팅 경로가 다르다 |
| Q4 | [TY] 묶음 A | 2026-12-20 00:39~00:41 | 8~12 | ①② 2 GB·mmap·2스레드, ④ **3072 MiB·`read`·1스레드**, initramfs 27,779,838 B | ① ② ④ | 번갈아 3바퀴. 설정은 Tyn 제약 때문에 다르다 |
| V1 | [VB] | 2026-12-13~19 | NucBox G3(N100), VirtualBox 7.2 on Hyper-V | 3 vCPU·2스레드(v0.2.0) 또는 2 vCPU·1스레드(기준 구성) | ② | 측정마다 조건이 다르다(표에 적음) |
| V2 | [LM] | 2026-12-19 | 같은 호스트, 주인 VM 하나가 같이 돎 | 기준 구성 3072 MB, 2 vCPU, ICH9, 광 디스크, NVMe 데이터 디스크, 1스레드 | ① | 3회(GUI) + 1회(헤드리스) |
| V3 | [NV] 6절 | 2026-12-19 | 같은 호스트 | 3072 MB, 2 vCPU, ICH9, **virtio-scsi 디스크·virtio-net**, 1스레드(`isolcpus=1`) | ③ | 5회. 기준 구성과 장치가 다르다 |

Tyn은 VirtualBox에서 시도하지 않았다([TY] 4절). N100 실물에서는 네 방식 모두 부팅해 보지 않았다.

## 2. 부팅 → 첫 토큰 (0.5B, QEMU/KVM)

첫 토큰은 부팅 직후 selftest(41토큰 프롬프트)의 `LLMOS first_token`이고, 시각은 **QEMU 시작부터 호스트 초**(펌웨어 포함)다. 값은 중앙값, 괄호는 범위.

| 묶음 | ① linux-min | ② Asterinas | ③ Nerves | ④ Tyn |
|---|---:|---:|---:|---:|
| Q1 (부하 6~7) | **3.15 s** | 4.41 s | — | — |
| Q2 (부하 19~20) | **4.77 s** (4.68~5.27) | 10.21 s (9.21~11.79) | — | — |
| Q3 (부하 11~16) | **3.99 s** (3.72~5.42) | 6.30 s (5.97~8.39) | 6.53 s (6.08~6.69) | — |
| Q4 (부하 8~12) | **3.42 s** (3.20~3.95) | 4.72 s (4.45~4.77) | — | 10.24 s (9.89~10.97) |

읽는 법:

- 네 묶음 모두에서 ①이 가장 빠르다. ②와의 차이는 대부분 **모델 로드**다. Asterinas는 로드가 느리고 부하가 높을수록 더 늘어난다([NA] 4절).
- ③이 ①보다 약 2.5초 늦은 것은 llm-os 앞 단계다. 디스크 부팅(SeaBIOS→GRUB→XZ 커널) 약 1.3초와 Nerves 사용자 공간(erlinit, BEAM, `nerves_pack`) 약 1.3초. llm-os 시작 → 첫 토큰은 ①③ 모두 2.33~2.34초다([NV]). Q3의 ①②는 `-kernel`이라 디스크 부팅 단계가 없다. 실물·VirtualBox에서는 ①도 부트로더를 거치므로 차이가 줄 것이다([NV], 추정).
- ④는 설정이 달라(3072 MiB, `read` 로드, 스레드 1) 같은 묶음이지만 조건이 같지 않다. 늦은 구간은 BEAM 부팅 4.3초다(시리얼 디버그 출력 약 1,900줄과 시스템 콜 흉내 탓으로 추정, [TY]).
- **②와 ③(6.30 vs 6.53 s)은 같은 묶음이지만 부팅 경로가 달라 우열을 가리지 않는다.**

### Flutter 첫 프레임

| | ① linux-min | ② Asterinas | ③ Nerves | ④ Tyn |
|---|---|---|---|---|
| QEMU | uptime 2.33 s(debug 엔진, 3072 MB, `-kernel`, [NA]) | uptime 5.61 s(debug 시제품, OVMF·USB·3 vCPU, [VB] flutter-ui.md) | 안 됨 | 안 됨 |
| VirtualBox 기준 구성 | uptime 4.63~5.41 s(release AOT, 3회, [LM]) | uptime 4.38 / 4.86 s(release AOT, 2회, [VB] flutter-ui.md) | 안 됨 | 시도 안 함 |

QEMU 두 값은 펌웨어·부팅 장치·vCPU가 달라 [NA]도 직접 비교하지 않았다. VirtualBox 두 값은 같은 구성이지만 다른 날·다른 VM이고 ②는 2회뿐이라 "비슷하다" 이상은 말하지 않는다.

## 3. 메모리 (0.5B)

사용량 = `MemTotal−MemFree`, **회수 불가** = `MemTotal−MemAvailable`, `selftest done` 직전 값. Asterinas는 `MemAvailable`을 `MemFree`와 같게 보고한다(페이지 캐시 회수 없음, [MEM]). 그래서 ②는 사용량 = 회수 불가다.

| 묶음 | ① linux-min | ② Asterinas | ③ Nerves | ④ Tyn |
|---|---:|---:|---:|---:|
| Q1 | 713 / **304 MB** | 696 / 696 MB | — | — |
| Q3 | 715 / **307 MB** | 696 / 696 MB | 743 / **250 MB** | — |
| Q4 | 736~745 / **328~336 MB** | 724~726 / 724~726 MB | — | 잴 수 없음(`/proc/meminfo` 없음). 해제가 없어 **쓴 것 전부가 회수 불가**. mmap 누적 1519 MiB, 호스트 QEMU RSS 2040~2066 MiB |
| V2(VirtualBox, 두 질문 뒤) | 752~760 / 344~351 MB | — | — | — |
| V3(VirtualBox) | — | — | 738~744 / 255~261 MB | — |

| | ① linux-min | ② Asterinas | ③ Nerves | ④ Tyn |
|---|---|---|---|---|
| 정상 속도 최저 게스트 메모리 | 768 MB([NA], Q2 시간대 1회씩) | 768 MB([NA]) | 768 MB([NV], 1회씩) | 3072 MiB가 전제(패치 2의 배치, [TY]) |
| 그 아래 | 느려지며 버팀(640 MB 3.1 tok/s) | **640 MB SIGSEGV**, 512 MB 정지 | 느려지며 버팀(640 MB 35.3 tok/s, 384 MB까지 통과) | — |
| 3B 회수 불가 | 1645 MB([NA], 한 점) | 3570 MB([MEM], 기본 mmap) | 미측정 | 미측정 |

- 사용량은 ①②③이 같은 수준이다. 차이는 **회수할 수 있느냐**다. ②의 원인과 줄이는 방법(패딩한 볼륨 + `llmos.load=direct`)은 [MEM]에 있다.
- ③이 ①보다 57 MB 작은 것은 루트가 RAM(tmpfs)이 아니라 디스크의 squashfs라 그 페이지를 회수할 수 있기 때문으로 보인다([NV], 추정).
- Q4의 ①② 값이 Q1보다 20~30 MB 큰 것은 initramfs 빌드 차이(15,991,808 B vs 27,779,838 B)로 본다([TY], 추정). 묶음 사이의 메모리 값도 이 정도는 다를 수 있다.
- ③ 640 MB의 35.3 tok/s는 1회 측정이라 [NV]도 단정하지 않았다.

## 4. 이미지 크기

| | ① linux-min | ② Asterinas | ③ Nerves | ④ Tyn |
|---|---|---|---|---|
| 커널 | 3.15 MB(bzImage) | 6.08 MB | 5.6 MB(bzImage, 공식 시스템) | 25.3 MB(strip, 이 중 24.9 MB가 커널에 넣은 `beam.smp`. 커널만 약 0.44 MB) |
| 나머지(모델 제외) | initramfs 16.0 MB(Flutter 없음) / 27.8 MB(release AOT Flutter) | 같은 initramfs | `.fw` 하나 40.0 MB(커널·시스템·릴리스·NIF 13.9 MB 포함, A/B 업데이트용) | cpio 약 38 MB(압축 못 함) |
| 합계(Flutter 없음) | **19.2 MB** | 22.1 MB | 40.0 MB | 약 63 MB |
| 출처 | [NA], [NV] 3절 | [NA], [NV] 3절 | [NV] 3절 | [TY] 3절 |

④의 cpio는 압축하지 않은 크기다(Tyn이 압축된 모듈을 풀지 못함). ③에는 A/B 펌웨어 업데이트(`fwup`), `heart`, `softdog`가 같이 들어 있다.

## 5. 드라이버 (화면·N100)

| | ① linux-min | ② Asterinas | ③ Nerves(공식 시스템) | ④ Tyn |
|---|---|---|---|---|
| 화면(Flutter가 쓰는 fbdev) | `simpledrm` + fbdev 에뮬레이션(실측, QEMU·VirtualBox) | 프레임버퍼 있음, 패치 `9002` `9006` `9011` | **없음**(`CONFIG_FB`·fbdev 에뮬레이션·simpledrm 꺼짐, 실측). virtio-gpu DRM만 | 없음 |
| N100 랜(I226-V `igc`) | 설정에 넣음, 빌드 확인. 실물 미확인 | 없음. 작성 2~3주 추정 | 없음(실측, `/proc/config.gz`) | 없음 |
| N100 USB(xHCI·HID·저장장치) | 설정에 넣음. QEMU `qemu-xhci`+`usb-storage` 확인. 실물 미확인 | 없음. xHCI+HID 3~6주 추정 | xHCI·HID·USB 저장장치 있음 | 없음 |
| N100 저장장치(NVMe·AHCI) | NVMe 있음(QEMU·VirtualBox 실측) | NVMe 있음(패치 `9003`) | **AHCI·NVMe 없음** | 없음(읽기 전용 cpio만) |
| Intel 그래픽·HDA | 넣지 않음(GOP 프레임버퍼로 그림, 실물 미확인) | 없음 | 없음 | 없음 |
| 출처 | [NA] 3·4절, [LM] | [NA], [n100-baremetal.md](n100-baremetal.md) 2절 | [NV] 5절 | [TY] 1절 |

③은 커스텀 Nerves 시스템(Buildroot 재빌드)이면 메인라인 드라이버를 그대로 켤 수 있다(추정, [NV]).

## 6. Flutter

| | ① linux-min | ② Asterinas | ③ Nerves | ④ Tyn |
|---|---|---|---|---|
| 지금 Flutter 화면 | **됨, 커널 패치 0**(QEMU 실측 [NA], VirtualBox 3회 실측 [LM]) | 됨, 커널 패치 2개(`9011` 미러 정지, `9012` 소켓 `FIONREAD`, [VB]) | **안 됨**: fbdev 없음. 커스텀 시스템 필요(추정) | **안 됨**: fork·exec 없음, 프레임버퍼·입력 없음 |
| 다음 단계(DRM dumb buffer, GPU) | 메인라인 DRM에서 바로 됨(추정) | 커널 작업 필요(추정) | virtio-gpu에는 dumb buffer 있음(QEMU만, 추정) | 커널에 프로세스 실행부터 필요 |

## 7. VirtualBox (NucBox G3, Intel N100, VirtualBox 7.2 on Hyper-V)

| | ① linux-min [LM] | ② Asterinas [VB] | ③ Nerves [NV] | ④ Tyn [TY] |
|---|---|---|---|---|
| 동작 | **됨**(3+1회, 채팅 6번 정답) | **됨**(14/14 부팅이 모델 준비까지) | **됨**(1스레드 설정에서 5/5) | **시도 안 함**. virtio-net modern 전용·GRUB 디스크 필요로 막힐 것(추정) |
| 장치 | 기준 구성 그대로(광 디스크, NVMe, virtio NIC) | 기준 구성 | **virtio-scsi 디스크, virtio-net**(공식 시스템에 AHCI·NVMe 없음) | — |
| 필요한 것 | 커널 인자 `clocksource=acpi_pm`(TSC 보정 실패, 4회 중 3회 시계 30배) | 커널 패치 9개(`9002`~`9010`) | 커널 인자 `isolcpus=1` + `llmos.threads=1`(2스레드는 5회 중 2회 정지) | — |
| `startvm` → `/healthz` 200 | 25.7 s(헤드리스, 1회), 33.1~36.0 s(GUI 3회, `startvm` 자체가 16~20 s) | 약 24 s(2026-12-13, 3 vCPU·2스레드) | 18.0 s(5회 중앙값, 1스레드) | — |
| 모델 로드(`load_ms`) | 6.1~7.5 s | 약 11 s(2026-12-13) / 13.2~14.6 s(v0.2.0, 2026-12-18) | 6.0~6.2 s | — |

**이 표의 시간은 서로 비교하지 않는다.** 측정 날짜, vCPU 수, 스레드 수, GUI 여부, 같은 호스트에서 다른 VM이 돌았는지가 모두 다르다. 같은 조건의 VirtualBox 비교는 아직 없다. 공통으로 드러난 것은 하나다. Hyper-V 위 VirtualBox에서는 마지막 vCPU가 추론으로 바쁘면 게스트 타이머가 멈춘다. ②는 커널 패치(`9009`, `spare_cpu=last`)로, ③은 리눅스 커널 인자 `isolcpus=1`로 그 vCPU를 비웠다. ①은 `spare_cpu=last`를 빼고 시험하지 않았다.

## 8. N100 실물

네 방식 모두 **실물 부팅은 하지 않았다.**

| | 상태 |
|---|---|
| ① linux-min | `mkusb.sh` USB 이미지(0.5B 포함 523 MB)를 QEMU UEFI USB 부팅으로 확인: `/healthz` 9초, API 채팅. 실물은 주인이 이번에는 하지 않기로 했다. #37 머지 전 조건 ([LM]) |
| ② Asterinas | USB 이미지와 QEMU+OVMF 확인([n100-baremetal.md](n100-baremetal.md)). 실물은 랜·USB 입력 드라이버가 없어 0.5B selftest(화면)만 잴 수 있다 |
| ③ Nerves | 해 보지 않음. 공식 시스템에 실물 드라이버가 없다 |
| ④ Tyn | 해 보지 않음. 드라이버 없음 |

## 9. 동시 연결·스레드

| | ① linux-min | ② Asterinas | ③ Nerves | ④ Tyn |
|---|---|---|---|---|
| llama 스레드 2개(QEMU) | 됨(Q1~Q4) | 됨(Q1~Q4) | 됨(Q3) | **안 됨**. 선점이 없어 ggml 배리어 스핀이 멈춤. 1개만 됨 |
| llama 스레드 2개(VirtualBox) | 시험 안 함(1스레드 + `spare_cpu=last`) | 됨, `9008` `9009` 패치로 | 공식 그대로 5회 중 2회 정지 | — |
| 동시 요청 | 따로 재지 않음 | 7B·Asterinas에서 동시 4개 FIFO, 대기 1.97~3.68 s, 큐 넘치면 429([gate4](gates/gate4-serving-chat.md)) | 따로 재지 않음 | 순차 요청 8~10개 뒤 BEAM 전체 정지(30회 중 8·10회, `/healthz` 300회 중 8회). **원인 미확인** |
| SSE 스트리밍 | 됨 | 됨 | 됨(앱 그대로) | **안 됨**(첫 조각 1~2개 뒤 정지) |

동시 요청 처리는 커널이 아니라 앱의 FIFO 큐가 정한다(단일 모델·단일 KV 캐시). 그래서 ①③에서도 같을 것으로 보지만 재지 않았다(추정).

## 10. 유지보수 부담

| | ① linux-min | ② Asterinas | ③ Nerves | ④ Tyn |
|---|---|---|---|---|
| 업스트림 | 리눅스 6.18 LTS(longterm) | `ec5bb9e` 고정 + elixir_unikernel 패치 | `nerves_system_x86_64` 1.35.5(리눅스 6.18.66, OTP 29) | `tyn-os/kernel` `8353f677`, 개인 규모, LICENSE 파일 없음 |
| 우리 패치 | **0**. 설정 조각 1개(`builder/linux-min/llmos.config`) | **12개**(`builder/asterinas-patches/9001`~`9012`) | 커널 0. 펌웨어 프로젝트 + NIF 빌드 스크립트. Flutter·실물에는 커스텀 시스템(Buildroot 트리) 필요 | 3개(`builder/tyn/`) + 이미지 인자 2개(`-MIscs 128`, `-mode embedded`) |
| 위 층 수정 | 0 | 0 | 0(NIF를 동적 `.so`로 빌드) | 0(단 `llmos.load=read`, `llmos.threads=1` 강제) |
| 커널 언어 | C | Rust | C | Rust |
| 덤 | — | 업스트림 기여 흐름(PR #4487 등) | A/B 업데이트, `heart`, `softdog` | — |
| 출처 | [NA] 6절 | `builder/asterinas-patches/`, [NA] 1절 | [NV] 1·7절 | [TY] 2·5절 |

## 11. 한눈에

같은 묶음 안의 비교와 각 문서의 판정만 옮겼다.

| 기준 | ① linux-min | ② Asterinas | ③ Nerves | ④ Tyn |
|---|---|---|---|---|
| 첫 토큰(같은 묶음 안 순위) | 가장 빠름(Q1~Q4) | ①보다 1.3~5.4 s 늦음 | ①보다 2.5 s 늦음(Q3, 부팅 경로 차이 포함) | ①보다 6.8 s 늦음(Q4, 설정 다름) |
| 회수 불가 메모리 | 낮음 | 높음(사용량 전부) | **가장 낮음** | 전부 |
| 이미지 | **가장 작음** | 작음 | 큼 | 큼 |
| 화면·N100 드라이버 | 메인라인, 설정에 있음(실물 미확인) | 직접 작성 필요 | 커스텀 시스템 필요 | 없음 |
| Flutter | 됨, 패치 0 | 됨, 패치 2 | 안 됨 | 안 됨 |
| VirtualBox | 됨(인자 1개) | 됨(패치 9개) | 됨(장치 변경 + 인자) | 시도 안 함 |
| N100 실물 | 미확인 | 미확인 | 미확인 | 미확인 |
| 스레드·연결 | 문제 없음 | 문제 없음(VirtualBox 패치) | VirtualBox 2스레드 정지 | 1스레드, 연결 정지 |
| 유지보수 | 설정 1개, 패치 0 | 고정 커밋 + 패치 12 | 공식 시스템이면 가벼움, 커스텀이면 Buildroot | 개인 프로젝트 + 패치 3 |

## 권장 (결정은 주인 몫)

아래는 위 숫자에서 나온 제안일 뿐이다. 기본 바탕을 무엇으로 할지는 주인이 정한다.

- **기본 바탕 제안: ① linux-min.** 네 묶음 모두에서 첫 토큰이 가장 빠르고, 회수 불가 메모리가 낮고, 이미지가 가장 작고, Flutter·VirtualBox가 커널 패치 없이 된다. N100에 필요한 드라이버가 메인라인에 있다. 단 N100 실물 확인이 남아 있다(주인 조건, #37의 머지 전 조건).
- **후보로 남길 것: ② Asterinas**(Rust 커널, 업스트림 기여 흐름, 클라우드 VM 경로), **③ Nerves**(펌웨어 업데이트·감시가 필요해질 때). ④ Tyn은 지금은 대안이 되지 못한다.

각 방식의 다음 할 일:

| 방식 | 다음 할 일 |
|---|---|
| ① linux-min | N100 실물 USB 부팅(랜 `igc`, USB 키보드, GOP 화면, 채팅). 7B를 linux-min에서 다시 재기. VirtualBox에서 `spare_cpu=last` 없이 2스레드 시험. `prompt_ms`가 부팅마다 8배 흔들리는 원인: KVM에서는 재현 안 됨. 유력 원인은 VirtualBox가 준 틀린 TSC 주파수(KVM에서 3배 느려짐, `lapic=notscdeadline`로 해소), VirtualBox 확인 남음([linux-min-prompt-jitter.md](linux-min-prompt-jitter.md)) |
| ② Asterinas | 선택 경로로 빌드가 깨지지 않게 유지. 메모리가 빠듯한 게스트에는 패딩 볼륨 + `llmos.load=direct`. 7B 재측정(호스트 여유 7 GB 이상일 때). 페이지 캐시 회수·O_DIRECT 문제를 업스트림에 낼지 결정 |
| ③ Nerves | `nerves_pack`을 덜어 사용자 공간 1.3초 줄이기 시험. Flutter·N100이 목표면 커스텀 시스템(fbdev·simpledrm·`igc`·AHCI/NVMe) 빌드 비용 재기. A/B 업데이트를 ①에 가져올지 검토 |
| ④ Tyn | 더 투자하지 않고 관찰. 쓰려면 선점 스케줄러, 연결 정지 원인, 메모리 회수, 파일 mmap, 블록 장치, 프로세스 실행이 필요하다(모두 커널 기능 단위) |

같은 조건의 비교가 더 필요하면 VirtualBox에서 네 방식을 같은 날·같은 VM 구성으로 한 번에 재는 것이 빠진 부분이다(①②③ 모두 VirtualBox 값은 있지만 조건이 다르다).
