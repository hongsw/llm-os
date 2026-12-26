# Asterinas 없이 llm-os를 만든다면: 후보 비교와 권장안

작성 2026-12-19. 이 문서는 판단 재료다.

**2026-12-19 갱신: 기본 빌드를 linux-min으로 바꾸는 변경이 들어왔다.** 주인 결정은 "VirtualBox·N100 확인 후 기본 커널을 Asterinas에서 linux-min으로 전환"이다. VirtualBox는 확인했고(아래 [VirtualBox 기준 구성](#virtualbox-기준-구성-2026-12-19)), **N100 실물은 아직 확인하지 않았다**(주인이 이번에는 실물 부팅을 하지 않기로 함). 그래서 전환 PR은 N100 확인을 머지 전 조건으로 남긴다. Asterinas는 선택 경로로 그대로 빌드된다(`scripts/build.sh kernel-asterinas`, `KERNEL=asterinas`, `run-virtualbox.ps1 -Kernel asterinas`, `mkusb.sh`에 `KERNEL=` 지정).

표시 규칙: **실측**은 이번에 돌려서 본 값, **추정**은 문서·소스만 보고 판단한 값, **미확인**은 확인할 방법이 없었던 것이다.

## 결론

- **가장 유력한 후보는 최소 설정으로 직접 빌드한 리눅스 LTS 커널**(이하 `linux-min`, 6.18.68)이다. 지금 쓰는 initramfs(`/init` + 정적 `beam.smp` + 정적 NIF + llama.cpp)와 Flutter 화면을 **한 줄도 바꾸지 않고** 그대로 돌렸다(실측).
- 0.5B 기준 부팅→첫 토큰은 Asterinas와 같거나 빠르고(부하 낮을 때 중앙값 3.15초 vs 4.41초), 메모리는 같은 수준이다. 큰 차이는 **회수할 수 없는 메모리**(0.5B 304 MB vs 696 MB, 3B 1645 MB vs 3570 MB)와 **실물 드라이버**(Intel I226-V 랜, xHCI, USB HID·저장장치, Intel 그래픽, HDA가 메인라인에 다 있다)다.
- 잃는 것은 "커널도 Rust"라는 전제와 작은 커널 표면이다. 이미지 크기는 오히려 작다(커널 3.15 MB vs 6.08 MB).
- Unikraft·Nanos 같은 다른 유니커널은 **가상머신 전용**이라 N100 실물과 Flutter(별도 프로세스)라는 지금의 두 목표에 맞지 않는다(추정, 실측 안 함).

권장안은 맨 아래 [권장안](#권장안) 절에 있다.

## 1. 왜 검토하나

Asterinas 위에서 llm-os는 동작하지만, 최근 작업에서 커널 쪽 비용이 계속 드러났다.

| 문제 | 근거 |
|---|---|
| 페이지 캐시 회수 없음 → 같은 모델에 메모리 더 필요, 모자라면 SIGSEGV | [asterinas-memory.md](https://github.com/hongsw/llm-os/blob/fix/asterinas-memory/docs/asterinas-memory.md) (PR #31) |
| ext2 O_DIRECT 파일 끝 EINVAL | 같은 문서 |
| 실물 랜·USB·오디오 드라이버 없음. 랜 2~3주, xHCI+HID 3~6주 추정 | [n100-baremetal.md](n100-baremetal.md) 2절 |
| Flutter 화면에 커널 패치 2개 필요(소켓 `FIONREAD`, 그래픽 모드 미러 정지) | PR #33 |
| VirtualBox용 패치 9개(`9002`~`9010`), 스레드 이동 없음 | [virtualbox.md](virtualbox.md), [게이트 3](gates/gate3-inference.md) |
| 업스트림 고정 `ec5bb9e` + elixir_unikernel 패치 + 우리 패치 10개(+PR #33의 2개) | `builder/asterinas-patches/` |

## 2. 후보

| 후보 | 무엇 | 이번에 한 것 |
|---|---|---|
| A. Asterinas (현재 기본) | `ec5bb9e` + 패치 | 같은 조건으로 다시 측정(기준선) |
| B. **linux-min** | 리눅스 6.18.68 LTS, `make tinyconfig` + [`builder/linux-min/llmos.config`](../builder/linux-min/llmos.config) (모듈 없음) | 새로 만들어 측정. Flutter, 장치 대용 확인 |
| B′. 지금의 리눅스 참조 커널 | Firecracker CI 6.1.155 `vmlinux-m0` | 같은 조건으로 측정(참고). NVMe·실물 드라이버가 없어 제품 후보는 아니다 |
| C. Unikraft (app-elfloader) | 리눅스 ELF를 그대로 올리는 바이너리 호환 모드 | 문서 조사만 |
| D. Nanos (NanoVMs) | 리눅스 ELF 하나를 돌리는 유니커널 | 문서 조사만 |

seL4/Microkit은 [M2 환경 기록](gates/m2-microkit-environment.md)에서 보듯 리눅스 ABI가 없어 BEAM을 그대로 올릴 수 없으므로 이번 비교에서 뺐다.

## 3. 비교표

| 기준 | A. Asterinas | B. linux-min | C. Unikraft | D. Nanos |
|---|---|---|---|---|
| 지금 코드 그대로(BEAM + 정적 NIF + llama.cpp) | 됨(실측) | **됨, 수정 0**(실측) | 정적 PIE면 이론상 가능. 우리 `beam.smp`가 PIE인지 미확인 | 리눅스 ELF를 돌리므로 가능성 높음(추정) |
| 부팅→첫 토큰, 0.5B, QEMU/KVM | 4.41초(실측, 아래 4절) | **3.15초**(실측) | 미측정 | 미측정 |
| 메모리, 0.5B 생성 중 사용량 / 회수 불가 | 696 / 696 MB | 713 / 304 MB | 미측정 | 미측정 |
| 정상 속도 최저 게스트 메모리, 0.5B | 768 MB(640에서 SIGSEGV) | 768 MB(그 아래는 느려지며 버팀) | 미측정 | 미측정 |
| 커널 이미지 | 6.08 MB | **3.15 MB**(bzImage) | 미확인 | 미확인 |
| QEMU/KVM(virtio) | 됨 | 됨 | 됨(KVM만 지원) | 됨 |
| VirtualBox | 됨(패치 9개) | **됨**(NucBox G3, 기준 구성, 3회 부팅·채팅, 실측). 커널 인자 `clocksource=acpi_pm` 하나 필요 | 안 됨(KVM 전용, 문서) | 미확인 |
| N100 실물 랜(I226-V) | 없음, 2~3주 추정 | 메인라인 `igc`를 넣었다(빌드 확인, 실물 미확인) | 없음(추정) | 없음(추정) |
| N100 USB 키보드·터치·저장장치 | 없음, 3~6주 추정 | 메인라인 xHCI·HID·`usb-storage`. QEMU `qemu-xhci`+`usb-storage`로 디스크 인식 확인 | 없음(추정) | 없음(추정) |
| Flutter 임베더(fbdev·DRM/KMS, evdev) | fbdev로 됨, 커널 패치 2개 필요(PR #33) | **fbdev로 됨, 패치 0**(실측, 채팅 두 턴). DRM/KMS·GPU 드라이버도 메인라인에 있다 | 별도 프로세스·glibc 로더 필요 → 맞지 않음(추정) | 단일 프로세스라 별도 프로세스인 지금 구조가 안 됨(Nanos README) |
| 업스트림 유지보수 | 고정 커밋 + 패치 다수, 버전 올리기 어려움 | 설정 조각 1개. LTS 패치 릴리스만 따라가면 됨. 패치 0 | 작은 커뮤니티, 바이너리 호환 모드는 x86-64만 | 회사 주도 프로젝트 |
| "커널도 Rust" / 작은 공격 표면 | 예 | **아니오**. C 커널, 설정으로 줄였을 뿐 | 아니오(C) / 작음 | 아니오(C) / 작음 |

## 4. 실측: linux-builder, 0.5B

### 환경

- 호스트: linux-builder(Ryzen 5 7600, RAM 30 GB 공유, RTX 4090은 쓰지 않음), KVM, QEMU 10.0.13(`llmos-qemu` 컨테이너), SeaBIOS + `-kernel`.
- 게스트: 2 GB, 2 vCPU. 모델은 Qwen2.5-0.5B-Instruct Q4_K_M, 4096 패딩한 ext2 볼륨(`mkmodel-volume.sh`), 기본 로드(mmap, 재배열 켬).
- initramfs: PR #31 브랜치 빌드(15,991,808 B, `llmos.memlog` 포함). 세 커널이 **같은 파일**을 쓴다.
- 커널: Asterinas `ec5bb9e` + 패치(`aster-nix-osdk-bin` 6,078,120 B), Firecracker 6.1.155(`vmlinux-m0`, 비압축 ELF 44,279,576 B), linux-min 6.18.68(`vmlinuz-min` 3,154,944 B).
- 측정: [`scripts/kernel-compare.sh`](../scripts/kernel-compare.sh). 시각은 **QEMU 시작부터 호스트 초**(펌웨어 포함)로, 해당 줄이 시리얼에 나온 때다. 첫 토큰은 부팅 직후 selftest(41토큰 프롬프트)의 `LLMOS first_token`. 메모리는 `selftest done` 직전의 `LLMOS mem` 줄에서 사용량 = `MemTotal−MemFree`, 회수 불가 = `MemTotal−MemAvailable`.
- 공용 장비라 호스트 부하가 크게 흔들렸다. 그래서 부하가 다른 두 묶음을 따로 적는다. **시간과 속도는 묶음 사이에 2배까지 차이 난다. 메모리는 흔들리지 않았다**(같은 설정의 반복 차이 수 MB).

### 묶음 1: 호스트 load average 6~7, 3회씩, 모델 볼륨 NVMe(B′만 virtio: NVMe 드라이버가 없음)

| | `/init` | 모델 준비 | **첫 토큰** | 로드(`load_ms`) | 생성 | 사용량 / 회수 불가 | 호스트 QEMU RSS |
|---|---:|---:|---:|---:|---:|---:|---:|
| A. Asterinas | 0.74 s | 4.11 s | **4.41 s** | 2028~2748 ms | 45.5~53.5 tok/s | 696 / 696 MB | 765 MB |
| B. linux-min | 1.02 s | 2.92 s | **3.15 s** | 1394~1798 ms | 50.1~54.7 tok/s | 713 / 304 MB | 812 MB |
| B′. Firecracker 6.1 | 0.71 s | 2.67 s | **2.93 s** | 1494~1574 ms | 49.2~52.8 tok/s | 728 / 386 MB | 862 MB |

(시간은 3회 중앙값)

### 묶음 2: 호스트 load average 19~20, 5회씩, 모델 볼륨 Asterinas NVMe·리눅스 둘은 virtio

| | `/init` | 모델 준비 | **첫 토큰**(중앙값, 범위) |
|---|---:|---:|---:|
| A. Asterinas | 1.66 s | 9.60 s | **10.21 s** (9.21~11.79) |
| B. linux-min | 1.86 s | 4.41 s | **4.77 s** (4.68~5.27) |
| B′. Firecracker 6.1 | 1.53 s | 5.10 s | **5.50 s** (5.31~6.21) |

읽는 법:

- 부팅→첫 토큰의 대부분은 커널 부팅이 아니라 **모델 로드**다. Asterinas는 로드가 느리고(PLAN 8절의 "약 70 MB/s"와 같은 현상) 호스트가 바쁠 때 더 크게 늘어난다(묶음 2에서 6.8초).
- linux-min은 `/init`까지가 Firecracker 커널보다 0.3초쯤 늦다. 압축된 bzImage의 압축 해제와 xHCI·AHCI 같은 실물 드라이버 초기화 때문으로 보인다(추정, 따로 재지 않음). 대상별로 드라이버를 덜어 내거나 압축 방식을 바꾸면 줄일 여지가 있다.
- **같은 0.5B에서 사용량은 세 커널이 거의 같다**(696~728 MB). 차이는 회수 가능 여부다. 리눅스 둘은 모델 파일 페이지를 회수 가능으로 잡는다. PR #31이 3B·7B에서 찾은 것과 같은 관계다.

### 최저 게스트 메모리, 0.5B (128 MB 간격, 1회씩, 묶음 2와 같은 시간대)

| 게스트 | A. Asterinas | B. linux-min | B′. Firecracker 6.1 |
|---|---|---|---|
| 1024 MB | 통과, 26.5 tok/s | 통과, 26.9 | 통과, 34.1 |
| 768 MB | 통과, 23.5 | 통과, 28.8 | 통과, 31.9 |
| 640 MB | **SIGSEGV**(`beam.smp killed by signal 11`) | 통과, **3.1** | 통과, **1.9** |
| 512 MB | **정지**(`Heap allocation error`) | 통과, **3.6** | 통과, **6.5** |

0.5B는 재배열 버퍼가 28 MiB뿐이라 정상 속도 최저치(768 MB)는 셋이 같다. 그 아래에서 리눅스는 가중치 페이지를 내보냈다 다시 읽으며 느리게 버티고, Asterinas는 죽는다(PR #31과 같은 양상).

### 3B, linux-min 한 점 (참고)

PR #31이 Asterinas·Firecracker로 잰 3B(`model-3b.raw`, 패딩 없음)를 linux-min으로 한 번씩 돌렸다.

| 게스트 | 결과 | 사용량 / 회수 불가 |
|---|---|---|
| 2560 MB | 통과, 생성 7.3 tok/s | 2463 / **1645 MB** |
| 2304 MB | 통과, 생성 1.6 tok/s | 2219 / 1644 MB |

회수 불가 1645 MB는 PR #31의 Firecracker 리눅스(1807 MB)와 같은 쪽이고 Asterinas(3570 MB)의 절반이다. 2560 MB의 생성 속도는 PR #31의 리눅스(14.1 tok/s)의 절반인데, 호스트 부하가 높은 때여서 커널 차이인지 부하인지 이번 측정으로는 가를 수 없다.

### Flutter 화면 (PR #33 이미지 그대로)

PR #33 브랜치로 만든 Flutter initramfs(46,310,065 B)를 **그대로** linux-min으로 부팅했다. 게스트 3072 MB·2 vCPU(VirtualBox 기준 VM과 같은 크기), QEMU std VGA, 커널 인자 `vga=0x343`(VESA 800x600x32) + `llmos.ui=flutter`. 키는 QEMU 모니터 `sendkey`(i8042 경로).

| 항목 | 값(실측) |
|---|---|
| 커널 패치 | **없음**. PR #33의 `9011`(그래픽 모드에서 미러 정지), `9012`(소켓 `FIONREAD`)에 해당하는 것이 리눅스에는 원래 있다 |
| 장치 | `/dev/fb0` 800x600 stride 3200(`simpledrm` + fbdev 에뮬레이션), `/dev/input/event1` AT 키보드, `/dev/tty0` 그래픽 모드 |
| 부팅 → Flutter 첫 프레임 | 게스트 uptime **2.33초**(PR #33의 Asterinas 5.61초는 OVMF·USB 부팅·3 vCPU라 조건이 달라 직접 비교하지 않는다) |
| 모델 준비 | uptime 2.58초 |
| 채팅 | 첫 화면 → 1번 → "hi", "ok" 두 턴 응답. 첫 응답 뒤 화면이 멈추지 않았다 |
| 메모리(두 턴 뒤 `/v1/llmos/status`) | 사용량 906 MB, 회수 불가 554 MB, Flutter 프로세스 RSS 101.7 MB, 호스트 QEMU RSS 1.1 GB |

처음엔 `vga=0x318`(24bpp)로 띄워 `flutter_fb`가 "only 32 bpp is supported"로 헤드리스가 됐다. 32bpp 모드를 주면 된다. 실물·VirtualBox에서는 GRUB의 `gfxpayload`가 같은 일을 한다(추정).

![linux-min에서 Flutter 첫 화면](images/linux-min-flutter-1-home.png)
![linux-min에서 Flutter 채팅 두 턴](images/linux-min-flutter-2-chat.png)

### VirtualBox 기준 구성 (2026-12-19)

NucBox G3(Intel N100)의 VirtualBox 7.2.22, 기준 구성(3072 MB, 2 vCPU, ICH9, BIOS, 광 디스크 부팅, NVMe 데이터 디스크)에서 linux-min + Flutter(release AOT) 이미지를 이 브랜치의 `scripts/run-virtualbox.ps1`로 VM부터 새로 만들어 부팅했다. 자세한 방법과 표는 [virtualbox.md](virtualbox.md#linux-min-the-default-kernel-2026-12-19). 모두 실측이다.

| 항목 | 값 |
|---|---|
| 헤드리스 첫 부팅(스크립트가 VM 생성 직후), `startvm` → `/healthz` 200 | 25.7 s(1회) |
| GUI 3회, `startvm` → Flutter 첫 프레임 | 34.19 / 36.09 / 33.18 s(게스트 uptime 5.41 / 5.40 / 4.63) |
| GUI 3회, `startvm` → 모델 준비 | 40.33 / 42.27 / 39.83 s(로드 6.1~7.5 s) |
| Flutter 채팅 질문 → 답 완료 | 영어 2.45~2.92 s, 한국어 1.90~2.10 s, 6번 모두 맞는 답 |
| 질문 → 첫 토큰(엔진 시작부터 `prompt_ms`) | 0.16~2.17 s, 부팅마다 크게 다름(원인 미확인) |
| 메모리(두 질문 뒤) | `beam.smp` RSS 685 MB, 회수 불가 344~351 MB, Flutter 28 MB |

- 같은 호스트에서 주인의 VM(`…-v020`)이 계속 돌고 있었다. 시간은 GRUB 대기 5초를 포함하고, `startvm --type gui`가 돌아오는 데만 16~20초 걸렸다.
- **새로 드러난 것: Hyper-V 위 VirtualBox에서 TSC 보정 실패.** 커널이 TSC를 25~37 MHz로 잘못 잡아(실제 806.4 MHz) 게스트 시간이 약 30배 빨리 갔다(4회 중 3회). 커널 인자 `clocksource=acpi_pm`으로 고쳤고 `run-virtualbox.ps1`이 넣는다. `tsc=unstable`(HPET), VM의 `--paravirt-provider kvm`(kvm-clock, TSC 806.4 MHz)도 각 1회 확인했다. TSC 주파수 자체는 여전히 틀려 커널의 짧은 지연(`udelay`)이 짧아지는데, 이 때문에 문제가 생긴 것은 보지 못했다(영향은 추정).
- Asterinas에서 화면에 보이던 로고·`[init]` 줄은 linux-min에서는 시리얼로만 간다(마지막 `console=`가 ttyS0). Flutter 첫 프레임 전까지 화면은 검다.

### 장치 대용 확인 (QEMU)

VirtualBox·N100의 장치를 QEMU에 있는 것으로 대신 붙여 linux-min 하나로 부팅했다: NIC `e1000`, 모델 볼륨 NVMe, `qemu-xhci` + `usb-kbd` + `usb-tablet` + `usb-storage`.

- `e1000`으로 DHCP 성공, NVMe 볼륨 마운트, xHCI 위 USB 저장장치가 `sda`로 붙음, selftest 통과(실측).
- `e1000`은 링크가 올라오기까지 시간이 걸려 `/init`의 DHCP가 두 번 실패하고 세 번째에 받았다(약 6초 추가). 실물 랜에서도 링크 대기가 생길 것이다(추정).
- USB 키보드 바인딩은 로그에 안 찍혀 확인하지 못했다. I226-V(`igc`)는 QEMU에 같은 장치가 없어 빌드에 넣은 것만 확인했다.

## 5. 측정하지 않은 후보: Unikraft, Nanos

| | Unikraft (app-elfloader) | Nanos |
|---|---|---|
| 리눅스 바이너리 | PIE ELF(정적·동적)를 바이너리 호환 모드로 올린다. x86-64만 [1][2] | 리눅스 ELF 하나를 그대로 돌린다 [3] |
| 실행 환경 | 바이너리 호환 모드는 **KVM만**(QEMU, Firecracker) [2] | 가상머신·클라우드(AWS 등) [3]. 실물 드라이버는 미확인 |
| 프로세스 | 단일 주소 공간. fork·exec 지원 정도 미확인 [1] | **단일 프로세스, 여러 프로그램 실행 불가**(README) [3] |
| llm-os에 맞나 | VirtualBox·N100 실물이 안 되고, Flutter를 별도 프로세스(glibc 로더로 실행)로 띄우는 지금 구조와 맞지 않을 가능성이 크다(추정) | Flutter가 별도 프로세스라 그대로는 안 된다. 실물 USB·랜도 없다(추정) |

둘 다 "부팅 = 서빙"인 클라우드 VM에는 매력이 있지만, 지금 llm-os의 목표(N100 실물 키오스크, VirtualBox, Flutter 화면)에서 Asterinas보다 나은 점이 보이지 않아 실측하지 않았다.

## 6. linux-min을 고르면 달라지는 것과 남는 일

그대로인 것:

- initramfs, `/init`, `beam.smp`, NIF, llama.cpp, Flutter 이미지, API. 이번 측정에서 하나도 바꾸지 않았다.
- `dlopen` 없음 같은 3절의 제약은 커널이 아니라 이미지(정적 musl `beam.smp`)의 성질이라 그대로다. 리눅스에서는 풀 수 있지만 풀 필요는 없다.

새로 생기는 일(추정):

1. ~~**VirtualBox 확인**~~ → 2026-12-19 확인(위). `run-virtualbox.ps1`이 `linux`/`initrd`로 부팅하고 `clocksource=acpi_pm`을 넣는다. Asterinas가 겪은 타이머 정지(`9009`)가 리눅스에서도 생기는지는 `spare_cpu=last`를 빼고 시험하지 않아 여전히 미확인이다.
2. **N100 실물**(미확인, 전환 PR의 머지 전 조건). `scripts/mkusb.sh`가 linux-min으로 USB 이미지를 만들고(0.5B 포함 523 MB), QEMU UEFI USB 부팅에서 `/healthz` 9초·API 채팅까지 확인했다. 실물에서는 아직 부팅하지 않았다. `igc`, xHCI, HID, `usb-storage`가 메인라인에 있으므로 [n100-baremetal.md](n100-baremetal.md)의 드라이버 작성 추정(랜 2~3주, xHCI+HID 3~6주)이 설정 확인 수준으로 줄어든다(추정). USB 저장장치가 되므로 모델을 initramfs 대신 USB 파티션에 둘 수 있다. Intel 그래픽(`i915`)과 HDA 오디오는 이번 설정에 넣지 않았다(펌웨어 파일, 크기 문제). GOP 프레임버퍼(`simpledrm`)로 Flutter는 그릴 수 있다(QEMU에서 확인한 경로와 같음, 실물 미확인).
3. **Flutter의 다음 단계**. PR #33이 "남은 일"로 둔 DRM dumb buffer 전환은 리눅스 DRM에서 바로 된다. GPU 가속(flutter-pi 같은 GBM/EGL 임베더)은 Mesa 사용자 공간이 필요하다(동적 링크, 크기 수십 MB, 추정).
4. **유지보수**. 설정 조각 하나와 LTS 버전 하나를 관리한다. 6.18은 2026-12 기준 longterm이다(kernel.org `releases.json`).
5. **부팅 다듬기**. `/init`까지 0.3초 차이를 줄이려면 대상별 설정(QEMU용·실물용) 분리, 압축 방식 변경을 시험한다.

잃는 것:

- "커널도 Rust", 메모리 안전한 커널이라는 프로젝트의 차별점. 리눅스 커널 표면은 설정으로 줄였어도 Asterinas보다 넓다.
- Asterinas 업스트림 기여(PR #4487 등)와 연결된 작업 흐름.

## 권장안

1. ~~기본은 그대로 두고, `linux-min`을 두 번째 커널로 정식 지원한다.~~ → 주인 결정(2026-12-19)으로 기본을 linux-min으로 바꾸는 중이다. VirtualBox 확인 끝, N100 실물 확인이 남았다.
2. **실물·VirtualBox·Flutter 목표에는 `linux-min`을 먼저 쓴다.** N100 키오스크와 Flutter 화면은 Asterinas에서 드라이버·커널 패치를 새로 써야 하지만 linux-min에서는 이미 있는 것을 켜는 일이다. 다음 확인 순서를 제안한다: ① NucBox G3 VirtualBox(3072 MB, 2 vCPU)에서 linux-min + Flutter 부팅 ② N100 실물 USB 부팅(랜·USB 키보드) ③ 7B 메모리(호스트에 7 GB 이상 여유가 있을 때).
3. **기본 커널을 바꿀지는 ①②의 결과를 보고 주인이 정한다.** 판단 기준은 "커널도 Rust"라는 차별점을 실물 드라이버 수개월치와 바꿀 가치가 있는가이다. Asterinas는 클라우드 VM(virtio·ENA) 경로와 업스트림 기여 용도로 남길 수 있다.
4. Unikraft·Nanos는 지금 목표(실물, Flutter 별도 프로세스)에 맞지 않아 더 보지 않는다.

## 재현

```sh
scripts/build.sh initramfs                # 또는 기존 build/initramfs.cpio.gz
scripts/build-linux-min.sh                # build/vmlinuz-min (Docker, cdn.kernel.org)
scripts/mkmodel-volume.sh                 # 0.5B, 패딩된 볼륨
# 한 커널을 n번 (memlog는 PR #31 이미지에서만 값이 나온다)
DISK=nvme MEM=2G SMP=2 MODEL_IMG=build/model.raw scripts/kernel-compare.sh linux-min 3
DISK=nvme MEM=2G SMP=2 MODEL_IMG=build/model.raw scripts/kernel-compare.sh asterinas 3
MEM=2G SMP=2 MODEL_IMG=build/model.raw scripts/kernel-compare.sh linux 3
# 대화형
KERNEL=linux-min MEM=2G scripts/run.sh
```

Flutter 확인은 `scripts/run.sh` 대신 `scripts/qemu.sh`를 직접 불러 `-display none -vga std -monitor unix:…`를 주고, 커널 인자에 `vga=0x343 llmos.ui=flutter`를 더했다. 화면은 모니터의 `screendump`, 키는 `sendkey`.

## 출처

1. Unikraft, Linux binary compatibility: https://unikraft.org/docs/concepts/compatibility , https://unikraft.org/guides/bincompat , FOSDEM 2024 발표 자료 https://archive.fosdem.org/2024/events/attachments/fosdem-2024-3386-linux-binary-compatible-unikernels-with-unikraft/slides/22472/fosdem24-unikraft-linuxbin_exqxPF3.pdf
2. Unikraft run-app-elfloader: https://github.com/unikraft/run-app-elfloader , static-pie-apps: https://github.com/unikraft/static-pie-apps
3. Nanos README: https://github.com/nanovms/nanos

출처 1~3은 웹 검색 결과의 요약으로 확인했고 각 페이지를 끝까지 읽어 대조하지는 않았다.
