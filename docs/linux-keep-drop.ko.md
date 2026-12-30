# 기존 리눅스에서 남길 것과 버릴 것

작성 2026-12-26, 기준 `main` `941676b`. 문서만 있고 코드·설정·계약은 바꾸지 않았다. 열린 PR은 "예정"으로만 적는다.

구현이 달라도 **하는 일(기능)** 이 같으면 남긴 것으로 본다. 그래서 세 갈래로 나누고, 정해지지 않은 것은 억지로 넣지 않고 **미정**으로 둔다.

| 표시 | 뜻 | 줄 수 |
|---|---|---:|
| **① 그대로** | 리눅스 부품을 그대로 쓴다 | 16 |
| **② 바꿈** | 기능은 남기고 구현을 바꾼다 | 22 |
| **③ 버림** | 지금 없고, 되살릴 계획도 없다 | 8 |
| **미정** | 정할 질문이 남았다 | 10 |

## 결론

1. **아래쪽(커널과 드라이버)은 남기고, 위쪽(사용자 공간)은 거의 다 바꾸거나 버린다.** 셸, systemd, 패키지 관리자, 데스크톱이 하던 일은 `/init`, `beam.smp`, Flutter 화면, HTTP API가 나눠 맡는다.
2. **① 은 커널에 따라 뜻이 다르다.** linux-min은 진짜 리눅스 6.18이다. 지금 기본인 Asterinas는 리눅스 코드를 쓰지 않고 리눅스와 같은 시스템 콜을 Rust로 다시 만든 커널이다. 그래서 이 문서의 분류는 **linux-min 기준**이고, Asterinas에서는 ①의 커널 줄이 모두 ②가 된다.
3. **소리는 되살려야 한다.** 목표는 OS 수준의 음성·화면 공유 대화인데, **두 커널 모두 소리 드라이버가 없다**([직접 확인](#소리-드라이버가-정말-없나)). linux-min은 설정을 켜면 되고, Asterinas는 드라이버를 새로 써야 한다.
4. 기본 커널을 linux-min으로 바꾸는 [PR #37](https://github.com/hongsw/llm-os/pull/37)은 아직 머지되지 않았다. N100 실물 확인이 남아 있다.

**그림 1. 기존 리눅스와 llm-os의 층**

색과 함께 글자 표시와 테두리로도 구분한다. ① 파랑·실선, ② 주황·굵은 선, ③ 회색·긴 점선, 미정 보라·짧은 점선.

```mermaid
flowchart LR
    subgraph LEG["범례"]
      direction TB
      K1["① 그대로"]:::keep
      K2["② 바꿈"]:::swap
      K3["③ 버림"]:::drop
      K4["미정"]:::open
    end
    subgraph LNX["기존 리눅스"]
      direction TB
      A1["② 데스크톱, X·Wayland"]:::swap
      A2["② 셸, 패키지 관리자"]:::swap
      A3["③ 기본 명령(coreutils)"]:::drop
      A4["② systemd, journald, D-Bus"]:::swap
      A5["미정: PipeWire"]:::open
      A6["① 커널: 프로세스,<br/>메모리, TCP/IP"]:::keep
      A7["① 드라이버: 디스크, 랜, 입력, 소리"]:::keep
      A8["③ 모듈, 스왑, 방화벽"]:::drop
      A9["① 펌웨어, GRUB"]:::keep
      A1 ~~~ A2 ~~~ A3 ~~~ A4 ~~~ A5 ~~~ A6 ~~~ A7 ~~~ A8 ~~~ A9
    end
    subgraph LLM["llm-os"]
      direction TB
      B1["② Flutter 화면,<br/>채팅 페이지"]:::swap
      B2["② 대화 API와<br/>도구 호출"]:::swap
      B3["② beam.smp<br/>감독 트리, 모델 큐,<br/>감사 로그"]:::swap
      B4["② /init 하나"]:::swap
      B5["① 커널: linux-min<br/>(Asterinas면 ②)"]:::keep
      B6["① 드라이버<br/>소리는 아직 없음"]:::keep
      B7["① 펌웨어, GRUB"]:::keep
      B1 ~~~ B2 ~~~ B3 ~~~ B4 ~~~ B5 ~~~ B6 ~~~ B7
    end
    LEG ~~~ LNX
    LNX ==> LLM
    classDef keep fill:#0b4f8a,color:#ffffff,stroke:#5aa9e6,stroke-width:2px
    classDef swap fill:#8a4500,color:#ffffff,stroke:#f0a050,stroke-width:4px
    classDef drop fill:#4a4a4a,color:#ffffff,stroke:#b0b0b0,stroke-width:2px,stroke-dasharray:8 4
    classDef open fill:#5b2a86,color:#ffffff,stroke:#c39be8,stroke-width:2px,stroke-dasharray:2 3
```

## 전체 표

읽는 법:

- **오늘**은 `main`에 있는 것만 적는다. **예정**은 계획, 열린 PR, 필요한 일이다. 계획 문서가 없으면 "없음"이라고 적는다.
- 커널에 따라 다르면 **A**(Asterinas, 지금 기본)와 **L**(linux-min)로 나눈다.
- 이유에 "판단"이라고 적은 것은 이 문서의 의견이다. 나머지는 링크한 기록에 근거가 있다.
- "계산한 설정"은 linux-min의 최종 `.config`를 이번에 다시 계산한 것이다([방법](#확인한-방법과-확인하지-못한-것)).

### 1. 부팅과 init

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 1 | 전원 뒤 장치 초기화 | BIOS·UEFI 펌웨어 | **① 그대로** | USB 이미지 하나가 UEFI와 BIOS에서 모두 뜬다 ([`mkusb.sh:4`](../scripts/mkusb.sh#L4)) | N100 실물 부팅 | 메인보드에 들어 있다. 바꿀 이유가 없다 |
| 2 | 커널을 메모리에 올리기 | GRUB | **① 그대로** | GRUB을 쓴다 ([`mkusb.sh:118`](../scripts/mkusb.sh#L118)). `main`의 스크립트는 A만 올린다(`multiboot2`, ([`mkusb.sh:85`](../scripts/mkusb.sh#L85))) | L용 `linux`/`initrd` 항목은 PR #37 | 모델까지 메모리에 올려 주므로 A에 USB 드라이버가 없어도 된다 |
| 3 | 진짜 루트로 넘어가기 | initramfs가 디스크 루트를 찾아 넘긴다 | **② 바꿈** | initramfs가 곧 루트다. 넘어가지 않는다 ([`run.sh:61`](../scripts/run.sh#L61)) | 없음 | 이미지가 바뀌지 않아야 한다([PLAN 5절](PLAN.md#5-llm이-운영체제를-설계로-옮기면)) |
| 4 | 첫 프로세스(PID 1) | systemd | **② 바꿈** | C 파일 하나인 `/init`: 마운트, 네트워크, 데이터 디스크, `beam.smp` 실행 ([`init.c:749`](https://github.com/bmalum/elixir_unikernel/blob/480878f819d0b0e1e51c65a2243daa71534d6836/init/init.c#L749)) | 없음 | 띄울 프로그램이 하나뿐이다 |
| 5 | 서비스 띄우고 되살리기 | systemd unit | **② 바꿈** | OTP 감독 트리 ([`application.ex:36`](../app/lib/llmos/application.ex#L36)). `beam.smp`가 죽으면 `/init`이 재부팅한다 ([`init.c:839`](https://github.com/bmalum/elixir_unikernel/blob/480878f819d0b0e1e51c65a2243daa71534d6836/init/init.c#L839)) | 없음 | 서비스가 모두 한 프로세스 안에 있다 |
| 6 | 전원 버튼과 종료 | systemd-logind | **② 바꿈** | `/init`이 `beam.smp`를 멈추고 끈다 ([`init.c:714`](https://github.com/bmalum/elixir_unikernel/blob/480878f819d0b0e1e51c65a2243daa71534d6836/init/init.c#L714)). A는 신호(SIGPWR), L은 입력 장치 이벤트로 받는다 ([`init.c:670`](https://github.com/bmalum/elixir_unikernel/blob/480878f819d0b0e1e51c65a2243daa71534d6836/init/init.c#L670)) | 없음 | 같은 `/init`이 두 커널을 처리한다 |
| 7 | 절전과 최대 절전 | 커널 suspend | **③ 버림** | 없음. L은 꺼져 있다(계산한 설정) | 없음 | 판단: 늘 켜 두는 기계다 |

### 2. 프로세스와 스케줄링

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 8 | 프로세스와 스레드 | fork, exec, futex, epoll | **① 그대로** | `beam.smp`, Flutter, exec 앱이 쓴다 ([`display.ex:143`](../app/lib/llmos/display.ex#L143)) ([`llmos.config:31`](../builder/linux-min/llmos.config#L31)) | 없음 | BEAM과 llama.cpp가 이것 위에서 돈다 |
| 9 | CPU 나누기 | 커널 스케줄러 | **① 그대로** | **A** 한번 정한 CPU에서 스레드를 옮기지 않는다 ([`mod.rs:285`](https://github.com/asterinas/asterinas/blob/ec5bb9ed798851b4c1854e791341321902ac8bc9/kernel/core/src/sched/sched_class/mod.rs#L285)). **L** 리눅스 것 그대로 | 소리를 넣으면 끊김을 재야 한다. L은 선점을 최소로 한 설정이다(`PREEMPT_NONE`, 계산한 설정) | 모델과 소리가 CPU를 나눠 쓰게 된다 |
| 10 | 누구 일을 먼저 할지 | nice, cgroup 가중치 | **② 바꿈** | 모델 요청 큐. 한 번에 하나, 온 순서대로 ([`engine.ex:121`](../app/lib/llmos/engine.ex#L121)) | 음성 먼저 처리([EVAL 3.6](EVAL.md#36-자원과-엔진)) | 여기서 귀한 자원은 CPU 시간이 아니라 모델의 차례다 |
| 11 | 정해진 시각에 일하기 | cron, systemd timer | **미정** | 없음 | 질문 Q1 | 사람이 시키지 않은 일을 하게 할지부터 정해야 한다 |
| 12 | 드라이버를 나중에 끼우기 | 커널 모듈, udev | **③ 버림** | 모두 커널 안에 넣는다. L은 모듈이 꺼져 있다(계산한 설정). 장치 파일은 devtmpfs가 만든다 ([`init.c:751`](https://github.com/bmalum/elixir_unikernel/blob/480878f819d0b0e1e51c65a2243daa71534d6836/init/init.c#L751)) | 없음 | 이미지에 파일을 덜 넣고, 부팅이 단순해진다 |

### 3. 메모리

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 13 | 가상 메모리와 mmap | 커널 메모리 관리 | **① 그대로** | 모델 파일을 mmap으로 읽는다([asterinas-memory](asterinas-memory.md)) ([`llmos.config:44`](../builder/linux-min/llmos.config#L44)) | 없음 | 큰 모델 파일을 복사 없이 쓴다 |
| 14 | 파일 캐시와 회수 | page cache | **① 그대로** | **A** 캐시는 있지만 회수하지 않는다 ([`meminfo.rs:47`](https://github.com/asterinas/asterinas/blob/ec5bb9ed798851b4c1854e791341321902ac8bc9/kernel/core/src/fs/fs_impls/procfs/meminfo.rs#L47)). **L** 모자라면 회수한다 | A는 업스트림에 달려 있다 | 0.5B에서 회수할 수 없는 메모리가 A 696 MB, L 304 MB다([비교](no-asterinas.md)) |
| 15 | 스왑 | 스왑 파티션, zram | **③ 버림** | 켜는 코드가 없다. **A** 시스템 콜도 없다. **L** 커널 코드는 기본값으로 들어 있다(계산한 설정) | 없음 | 판단: 모델이 디스크로 밀려나면 답이 너무 느려진다 |
| 16 | 메모리가 모자랄 때 | OOM killer, systemd-oomd | **② 바꿈** | 계약만 있다([memory-pressure](memory-pressure.ko.md)). **A** `beam.smp`가 SIGSEGV로 죽는다. **L** 커널의 OOM killer뿐이다 | 오래된 대화부터 줄이는 관리자, [PR #67](https://github.com/hongsw/llm-os/pull/67)(열림) | 하나뿐인 프로그램을 죽이면 기계가 멈춘다. 대화를 줄이는 편이 낫다 |

### 4. 파일 시스템과 저장

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 17 | 파일과 디렉터리 | VFS, ext4 | **① 그대로** | 데이터 디스크는 ext2다 ([`llmos.config:62`](../builder/linux-min/llmos.config#L62)). **A** 자체 ext2(패치 `9010`, `9013`) | 없음 | 두 커널이 함께 쓸 수 있는 형식이다 |
| 18 | 전원이 나가도 남기기 | ext4 저널, fsck | **② 바꿈** | 한 줄마다 fsync하고 해시로 잇는다 ([`store.ex:14`](../app/lib/llmos/store.ex#L14)). 데이터 디스크는 동기 쓰기로 마운트한다 ([`0002-data-volume-sync-mount.patch:17`](../builder/init-patches/0002-data-volume-sync-mount.patch#L17)) | 없음 | ext2에는 저널이 없다. 작은 상태 파일만 쓴다([시험](persistence.ko.md#13-전원-차단-실기-확인과-고침-2026-12-25)) |
| 19 | 시스템과 데이터 나누기 | 쓸 수 있는 `/usr`, `/etc`, `/var` | **② 바꿈** | 시스템은 이미지, 바뀌는 것은 `/data`뿐이다 ([`setup.ex:38`](../app/lib/llmos/setup.ex#L38)) | 없음 | 재부팅하면 늘 같은 상태에서 시작한다 |
| 20 | 다른 파일 시스템과 볼륨 | Btrfs, XFS, FAT, NFS, LVM, RAID | **③ 버림** | **A** exFAT, overlayfs, virtiofs 코드가 있지만 쓰지 않는다. **L** 꺼져 있다(계산한 설정) | 없음 | 디스크는 모델과 상태를 담는 볼륨 하나면 된다 |
| 21 | 디스크 암호화 | dm-crypt, LUKS | **미정** | 없음 | 질문 Q2 | 기계를 어디에 두고 쓰는지에 달렸다 |

### 5. 드라이버

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 22 | 디스크 | NVMe, AHCI, USB 저장장치 | **① 그대로** | **A** NVMe, virtio만. **L** NVMe, AHCI, USB 저장장치, virtio ([`llmos.config:109`](../builder/linux-min/llmos.config#L109)) | N100 실물 확인 | 모델을 읽어야 한다 |
| 23 | 유선 랜 | igc, e1000, r8169 | **① 그대로** | **A** virtio-net, ENA만. **L** igc, e1000, e1000e, r8169, virtio-net ([`llmos.config:95`](../builder/linux-min/llmos.config#L95)) | N100의 I226-V(igc) 실물 확인 | A는 실물 랜 드라이버를 새로 써야 한다([추정 2~3주](n100-baremetal.md#필요한-작업량추정)) |
| 24 | Wi-Fi와 블루투스 | cfg80211, BlueZ | **미정** | 없음. L은 `CFG80211`, `BT`가 꺼져 있다(계산한 설정) | 질문 Q3 | NucBox G3에는 Wi-Fi 장치가 없다([장치 목록](n100-baremetal.md#1-nucbox-g3-장치-목록)). 블루투스 헤드셋은 음성과 이어진다 |
| 25 | 키보드와 USB 입력 | i8042, xHCI, HID, evdev | **① 그대로** | **A** PS/2(i8042), virtio-input만. USB가 없다. **L** PS/2, USB 키보드·터치 드라이버 ([`llmos.config:117`](../builder/linux-min/llmos.config#L117)) | 화면 앱의 마우스·터치([남은 일](flutter-ui.md#남은-일)) | 지금 화면 앱은 키보드만 받는다 |
| 26 | 화면 출력 | DRM/KMS, fbdev | **① 그대로** | 펌웨어가 켠 화면을 `/dev/fb0`으로 쓴다 ([`flutter_fb.c:88`](../native/flutter_fb/flutter_fb.c#L88)) ([`llmos.config:79`](../builder/linux-min/llmos.config#L79)) | DRM으로 옮기기([남은 일](flutter-ui.md#남은-일)) | GPU 드라이버 없이도 그릴 수 있다 |
| 27 | GPU | i915, amdgpu, NVIDIA | **미정** | 없음. 그리기와 추론 모두 CPU다 | 질문 Q4 | 화면, 영상, 추론 중 무엇에 쓸지에 따라 필요한 것이 다르다 |

### 6. 네트워크

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 28 | TCP/IP와 소켓 | 커널 네트워크 스택 | **① 그대로** | **A** Rust 스택(smoltcp 기반) ([`Cargo.toml:17`](https://github.com/asterinas/asterinas/blob/ec5bb9ed798851b4c1854e791341321902ac8bc9/kernel/libs/aster-bigtcp/Cargo.toml#L17)). **L** 리눅스 것 ([`llmos.config:86`](../builder/linux-min/llmos.config#L86)) | 없음 | API가 HTTP다 |
| 29 | IPv6 | 커널 IPv6 | **③ 버림** | L은 일부러 껐다 ([`llmos.config:89`](../builder/linux-min/llmos.config#L89)). A도 IPv4 주소만 받아 온다 | 없음 | L에서 가상 장치 `sit0`이 먼저 잡혀 DHCP를 가로챌 수 있다 |
| 30 | 주소 받기 | NetworkManager, dhclient | **② 바꿈** | **A** 커널 안 DHCP를 기다린다 ([`init.c:301`](https://github.com/bmalum/elixir_unikernel/blob/480878f819d0b0e1e51c65a2243daa71534d6836/init/init.c#L301)). **L** `/init`의 작은 DHCP. 주소를 갱신하지 않는다 ([`init.c:267`](https://github.com/bmalum/elixir_unikernel/blob/480878f819d0b0e1e51c65a2243daa71534d6836/init/init.c#L267)) | 없음 | 부팅 때 주소 하나면 된다 |
| 31 | 이름 찾기 | glibc, systemd-resolved | **② 바꿈** | Erlang의 이름 풀이를 쓴다. 설정은 `/init`이 쓴다 ([`init.c:407`](https://github.com/bmalum/elixir_unikernel/blob/480878f819d0b0e1e51c65a2243daa71534d6836/init/init.c#L407)) | 없음 | 외부 프로그램이 필요 없다 |
| 32 | 나가는 TLS | OpenSSL 라이브러리와 인증서 묶음 | **② 바꿈** | Erlang `ssl`과 이미지 속 인증서 묶음 ([`upstream.ex:132`](../app/lib/llmos/upstream.ex#L132)) | 없음 | 동적 라이브러리가 없다 |
| 33 | 들어오는 TLS | nginx, certbot | **미정** | 없음. HTTP만 연다 ([`application.ex:42`](../app/lib/llmos/application.ex#L42)) | 질문 Q5 | 다른 기기의 브라우저로 마이크와 화면을 쓰려면 HTTPS가 필요하다([EVAL 5절](EVAL.md#5-어디서-듣고-말하고-보는가)) |
| 34 | 방화벽 | nftables, ufw | **③ 버림** | 없음. L은 `NETFILTER`가 꺼져 있다(계산한 설정) | 없음 | 판단: 네트워크에 여는 포트가 하나다. 막는 일은 API 키와 바깥 프록시가 맡는다([README](../README.md#quick-start)) |

### 7. 사용자, 권한, 격리

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 35 | 관리자 확인 | 계정, 로그인, sudo | **② 바꿈** | 사용자는 하나고 로그인이 없다. 변경은 서명된 관리 토큰으로 승인한다 ([`router.ex:818`](../app/lib/llmos/router.ex#L818)) | 앱별 토큰([앱 7장](apps/README.md#7-남은-일)) | 부르는 쪽이 사람이 아니라 모델일 수 있다 |
| 36 | 할 수 있는 일 제한 | seccomp, SELinux, AppArmor | **② 바꿈** | 모델은 도구 표에 있는 다섯 가지만 부른다. 바꾸는 두 가지는 승인이 필요하다 ([`llmos-tools.v1.json:27`](../app/priv/schemas/llmos-tools.v1.json#L27)) | 도구 늘리기 | 제한 대상이 프로세스가 아니라 모델이다. **앱은 이 표로 제한되지 않는다** |
| 37 | 앱 격리 | 네임스페이스, cgroup, 컨테이너 | **넣음**(linux-min의 `exec` 앱) | 작은 실행기가 가둔다. 가둘 수 없는 앱은 사람이 허락해야 뜬다([앱 4장](apps/README.md#4-권한-경계)). **A** mount·UTS·IPC·cgroup 네임스페이스 코드가 있다. PID·네트워크·user는 새로 만들 수 없어 가두지 못한다. **L** 켰다(user는 끔) | [security-layers](security-layers.ko.md) | 모르는 사람의 앱을 받을지에 달렸다 |

### 8. 프로세스 사이 통신(IPC)

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 38 | 소켓과 파이프 | Unix 소켓, pipe | **① 그대로** | 화면은 `/tmp/llmos.sock`으로 API를 부른다 ([`display.ex:34`](../app/lib/llmos/display.ex#L34)) | 없음 | 네트워크가 없어도 된다 |
| 39 | 서비스끼리 부르기 | D-Bus | **② 바꿈** | 안에서는 BEAM 메시지, 밖에서는 HTTP API ([`router.ex:295`](../app/lib/llmos/router.ex#L295)) | 없음 | 화면, 앱, 바깥 클라이언트가 같은 API를 쓴다 |
| 40 | 옛 방식 IPC | SysV IPC, POSIX 메시지 큐 | **③ 버림** | **A** 세마포어만 있다. **L** 꺼져 있다(계산한 설정) | 없음 | 쓰는 프로그램이 없다 |

### 9. 셸과 기본 프로그램

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 41 | 기계에 일 시키기 | bash | **② 바꿈** | 대화 API와 도구 호출 ([`router.ex:295`](../app/lib/llmos/router.ex#L295)) ([`tools.ex:1`](../app/lib/llmos/tools.ex#L1)) | 도구 늘리기 | 말로 쓰는 기계다. 개발용으로만 IEx 셸이 있다 ([`Makefile:61`](../Makefile#L61)) |
| 42 | 기본 명령 | coreutils, util-linux | **③ 버림** | 하나도 없다. 릴리스 스크립트도 지운다 ([`release_steps.ex:17`](../app/lib/llmos/release_steps.ex#L17)) | 없음 | 부를 셸이 없다 |
| 43 | C 라이브러리 | 함께 쓰는 glibc와 동적 로더 | **② 바꿈** | musl을 `beam.smp`에 정적으로 넣는다 ([`Dockerfile:100`](../builder/Dockerfile#L100)). glibc는 Flutter용으로 `/opt/flutter`에만 있다 ([`display.ex:27`](../app/lib/llmos/display.ex#L27)) | 없음 | 파일 하나로 끝난다. 대신 실행 중에 NIF를 넣을 수 없다 |
| 44 | 프로그램 설치 | apt, dnf | **② 바꿈** | 앱 폴더를 이미지나 데이터 디스크에 넣고 재부팅한다 ([`apps.ex:44`](../app/lib/llmos/apps.ex#L44)) | 설치·삭제 API([앱 7장](apps/README.md#7-남은-일)) | 시스템은 바뀌지 않고 앱만 얹는다 |

### 10. 로그와 시간

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 45 | 로그 남기기 | journald, syslog | **② 바꿈** | 변경은 디스크의 감사 로그에 남긴다 ([`store.ex:9`](../app/lib/llmos/store.ex#L9)). 나머지는 콘솔에 찍고 저장하지 않는다 ([`system.ex:41`](../app/lib/llmos/system.ex#L41)) | 없음 | 꼭 남길 것은 "누가 무엇을 바꿨나"다 |
| 46 | 시계 | RTC, 커널 시계 | **① 그대로** | 메인보드 시계를 UTC로 읽고 그대로 믿는다([측정](admin-token.ko.md#게스트-시계-2026-12-25-측정)) | 없음 | 토큰 만료를 이 시계로 본다 |
| 47 | 인터넷으로 시계 맞추기 | chrony, systemd-timesyncd | **미정** | `/init`에 기능은 있지만 `uniapp.ntp=`를 줄 때만 켜진다 ([`init.c:554`](https://github.com/bmalum/elixir_unikernel/blob/480878f819d0b0e1e51c65a2243daa71534d6836/init/init.c#L554)). 우리 스크립트는 켜지 않는다 | 질문 Q7 | 승인 판단이 바깥 네트워크에 기대게 된다 |
| 48 | 시간대 | tzdata | **② 바꿈** | 55곳의 작은 표 ([`timezones.json:1`](../app/priv/timezones.json#L1)) | 없음 | 화면과 모델에게 현지 시각만 알려 주면 된다([timezone](timezone.ko.md)) |

### 11. 화면

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 49 | 글자 콘솔 | 커널 VT와 getty | **① 그대로** | VT를 쓴다 ([`llmos.config:70`](../builder/linux-min/llmos.config#L70)). 로그인 대신 채팅이 뜬다 ([`console.ex:43`](../app/lib/llmos/console.ex#L43)) | 없음 | Flutter가 안 뜰 때 쓰는 화면이다 |
| 50 | 창과 데스크톱 | X, Wayland, GNOME | **② 바꿈** | Flutter가 `/dev/fb0`에 바로 그린다. 한 번에 화면 하나 ([`display.ex:142`](../app/lib/llmos/display.ex#L142)) | 없음 | 주인 결정(2026-12-19): GUI는 Flutter가 맡는다([flutter-ui](flutter-ui.md)) |
| 51 | 한글 입력과 글꼴 | IBus, fontconfig | **② 바꿈** | 앱 안의 두벌식 조합기와 글꼴 ([`hangul.dart:1`](../ui/flutter/lib/hangul.dart#L1)) | 없음 | 입력기와 시스템 글꼴이 없다 |
| 52 | 화면 공유 | PipeWire와 데스크톱 포털 | **미정** | 없음 | 질문 Q8 | 누구의 화면을 누구에게 보여 줄지에 따라 필요한 것이 다르다 |

### 12. 소리

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 53 | 마이크와 스피커 장치 | ALSA 드라이버 | **① 그대로** | **아직 없다. 두 커널 모두**([확인](#소리-드라이버가-정말-없나)) | 되살려야 한다. **L** 설정 켜기. **A** 드라이버 새로 쓰기([2~4주 추정](n100-baremetal.md#필요한-작업량추정), USB 오디오는 xHCI가 먼저) | 기계에게 직접 말하려면 꼭 필요하다 |
| 54 | 소리 섞기와 메아리 지우기 | PipeWire, PulseAudio | **미정** | 없음 | 질문 Q9 | 소리를 쓰는 프로그램이 하나면 큰 소리 서버가 필요 없을 수 있다 |

### 13. 원격 접속과 업데이트

| # | 기능 | 기존 리눅스 | 분류 | 오늘 | 예정 | 이유 |
|---|---|---|---|---|---|---|
| 55 | 멀리서 다루기 | SSH | **② 바꿈** | HTTP API로 상태를 보고, 관리 토큰으로 변경을 승인한다 ([`router.ex:76`](../app/lib/llmos/router.ex#L76)) ([`router.ex:211`](../app/lib/llmos/router.ex#L211)) | 없음 | 들어가서 칠 셸이 없다 |
| 56 | 업데이트와 되돌리기 | apt upgrade, GRUB의 옛 커널 | **미정** | 사람이 새 이미지로 바꿔 부팅한다. 자동 업데이트도 자동 되돌리기도 없다([비교](base-nerves.md)) | 질문 Q10 | 설정 되돌리기 도구는 있지만 이미지 되돌리기는 다른 일이다 |

## 부팅 흐름

**그림 2. 기존 리눅스와 llm-os의 부팅**

```mermaid
flowchart TB
    subgraph O["llm-os"]
      direction TB
      O1["① 펌웨어"]:::keep --> O2["① GRUB<br/>커널과 initramfs를<br/>메모리로"]:::keep
      O2 --> O3{"커널"}
      O3 -->|"지금 기본"| O4["② Asterinas<br/>커널이 DHCP"]:::swap
      O3 -->|"PR #37, 열림"| O5["① linux-min<br/>/init이 DHCP"]:::keep
      O4 --> O6["② /init<br/>네트워크,<br/>/data 마운트"]:::swap
      O5 --> O6
      O6 --> O7["② beam.smp: API 열기"]:::swap
      O7 --> O8["② 화면: Flutter 또는 콘솔"]:::swap
      O7 --> O9["② 모델 로드<br/>또는 게이트웨이"]:::swap
      O8 --> O10["대화"]:::plain
      O9 --> O10
    end
    subgraph L["기존 리눅스"]
      direction TB
      L1["① 펌웨어"]:::keep --> L2["① GRUB"]:::keep
      L2 --> L3["① 커널"]:::keep
      L3 --> L4["② initramfs<br/>루트 찾기"]:::swap
      L4 --> L5["② systemd<br/>서비스 수십 개"]:::swap
      L5 --> L6["② 로그인"]:::swap
      L6 --> L7["② 셸 또는<br/>데스크톱"]:::swap
    end
    classDef keep fill:#0b4f8a,color:#ffffff,stroke:#5aa9e6,stroke-width:2px
    classDef swap fill:#8a4500,color:#ffffff,stroke:#f0a050,stroke-width:4px
    classDef plain fill:#ffffff,color:#111111,stroke:#777777,stroke-width:2px
```

QEMU에서 `-kernel`로 바로 띄울 때(([`run.sh:61`](../scripts/run.sh#L61)))는 GRUB을 거치지 않는다. 단계별 시각은 [architecture.md 2절](architecture.md#2-부팅-순서)에 있다.

## 바꾼 것의 짝

**그림 3. 리눅스 부품이 하던 일을 지금 누가 하나**

왼쪽 회색은 원래 리눅스 부품, 오른쪽 주황(굵은 테두리)은 llm-os에서 그 일을 하는 것이다. 모두 ② 바꿈이다. 점선 화살표는 아직 `main`에 없다.

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 18}}}%%
flowchart LR
    S1["systemd"]:::old --> I["/init"]:::new
    S1 --> SUP["OTP 감독 트리"]:::new
    S2["NetworkManager"]:::old --> I
    S3["bash"]:::old --> API["대화 API,<br/>도구 호출"]:::new
    S4["SSH, D-Bus"]:::old --> HTTP["HTTP API"]:::new
    S5["sudo, 로그인"]:::old --> TOK["서명된 관리 토큰"]:::new
    S6["seccomp, SELinux"]:::old --> TOOL["도구 표와 승인"]:::new
    S7["journald,<br/>ext4 저널"]:::old --> LOG["감사 로그<br/>한 줄마다 fsync"]:::new
    S8["nice,<br/>cgroup 가중치"]:::old --> Q["모델 요청 큐"]:::new
    S9["X·Wayland, IBus"]:::old --> FL["Flutter 화면"]:::new
    S10["apt"]:::old --> PKG["새 이미지, 앱 폴더"]:::new
    S11["glibc, resolved, tzdata"]:::old --> BEAM["beam.smp 안의<br/>musl, Erlang,<br/>작은 표"]:::new
    S12["OOM killer"]:::old -.-> PR["대화 줄이기<br/>(PR #67, 열림)"]:::new
    classDef old fill:#3a3a3a,color:#ffffff,stroke:#b0b0b0,stroke-width:2px
    classDef new fill:#8a4500,color:#ffffff,stroke:#f0a050,stroke-width:4px
```

바꾸면서 줄어든 것도 있다.

- **모델 요청 큐**는 CPU를 나누지 않는다. CPU는 여전히 커널이 나눈다.
- **도구 표**는 모델만 막는다. 설치한 앱은 막지 않는다.
- **HTTP API**는 정해진 일만 한다. SSH처럼 아무 명령이나 돌릴 수 없다.
- **감사 로그**는 변경만 남긴다. 일반 로그는 재부팅하면 사라진다.

## 버린 것과 잃는 것

| # | 버린 것 | 왜 | 잃는 것 |
|---|---|---|---|
| 7 | 절전 | 늘 켜 두는 기계다 | 쉬는 동안의 전기, 배터리 기기에서 쓰기 |
| 12 | 커널 모듈, udev | 필요한 드라이버를 커널에 넣어 둔다 | 새 장치가 생기면 커널을 다시 빌드해야 한다 |
| 15 | 스왑 | 모델이 밀려나면 너무 느리다 | 메모리가 잠깐 모자랄 때의 여유 |
| 20 | 다른 파일 시스템, LVM, RAID | 데이터 볼륨 하나면 된다 | 사람이 꽂은 USB 메모리(FAT, exFAT) 읽기, 디스크 고장 대비 |
| 29 | IPv6 | L에서 DHCP를 방해할 수 있었다 | IPv6만 있는 네트워크에서 쓰기 |
| 34 | 방화벽 | 여는 포트가 하나다 | 주소별로 막기, 나가는 연결 막기 |
| 40 | SysV IPC, POSIX 메시지 큐 | 쓰는 프로그램이 없다 | 이것을 쓰는 옛 프로그램(일부 데이터베이스) 실행 |
| 42 | 기본 명령 | 셸이 없다 | 고장 난 기계 앞에서 직접 살펴보기 |

리눅스 커널에 코드가 있는 것은 linux-min에서 설정으로 되살릴 수 있다. Asterinas에서는 새로 써야 하는 것이 많다.

## 커널에 따라 달라지는 것

| 기능 | Asterinas(지금 기본) | linux-min(PR #37이 기본으로 제안) |
|---|---|---|
| 리눅스 코드 | 없음. 같은 시스템 콜을 Rust로 다시 만듦 | 6.18.68, 작은 설정 ([`build-linux-min.sh:15`](../scripts/build-linux-min.sh#L15)) |
| 파일 캐시 회수 | 안 함 | 함 |
| 메모리가 모자라면 | SIGSEGV로 죽거나 멈춤 | OOM killer |
| 실물 랜, USB | 없음 | 드라이버를 넣음. **실물은 미확인** |
| DHCP | 커널이 함. 주소를 갱신함 | `/init`이 함. 갱신 안 함 |
| 네임스페이스 | 일부 있음(PID, 네트워크 제외) | 꺼짐. 설정으로 켤 수 있음 |
| 소리 | 없음. 새로 써야 함 | 없음. 설정으로 켤 수 있음 |
| Flutter 화면 | 커널 패치 2개 필요 | 패치 없이 됨([실측](no-asterinas.md#flutter-화면-pr-33-이미지-그대로)) |

기본 커널을 바꾸는 일은 주인이 정한다. 비교 자료는 [no-asterinas.md](no-asterinas.md)와 [base-compare.md](base-compare.md)에 있다.

## 음성과 화면 공유까지 가려면

목표는 전원을 켠 기계와 말하고 화면을 함께 보며 대화하는 것이다. 지금 음성은 이미지 밖에서 한 실험만 있다([실험 1](gates/exp1-voice-roundtrip.md), [실험 2](gates/exp2-barge-in.md)).

### 소리 드라이버가 정말 없나

없다. 이전 분석을 그대로 믿지 않고 다시 확인했다.

- **linux-min.** [설정 파일](../builder/linux-min/llmos.config#L1) 어디에도 `CONFIG_SOUND`나 `CONFIG_SND`가 없다. 리눅스 6.18.68의 Kconfig로 최종 설정을 계산하니 `# CONFIG_SOUND is not set`이다. 카메라 쪽 `CONFIG_MEDIA_SUPPORT`도 꺼져 있다.
- **Asterinas.** 고정 커밋 `ec5bb9e`의 드라이버 폴더([core/comps](https://github.com/asterinas/asterinas/tree/ec5bb9ed798851b4c1854e791341321902ac8bc9/kernel/core/comps), [comps](https://github.com/asterinas/asterinas/tree/ec5bb9ed798851b4c1854e791341321902ac8bc9/kernel/comps))에 소리도 USB도 없다. 업스트림 패치와 우리 패치도 더하지 않는다.

### 돌아와야 하는 것

| 필요한 것 | linux-min | Asterinas | 표 |
|---|---|---|---|
| USB 마이크·스피커 | `SOUND`, `SND`, `SND_USB_AUDIO`를 켠다. 설정이 서로 맞는 것은 계산으로 확인했다. 빌드와 소리는 미확인 | xHCI, USB 코어, USB 오디오를 모두 새로 쓴다 | 25, 53 |
| 모니터 스피커(HDMI) | `SND_HDA_INTEL`과 HDMI 코덱. Intel 그래픽 드라이버(`i915`)도 필요할 것이다(추정) | HDA와 코덱을 새로 쓴다 | 27, 53 |
| QEMU에서 시험 | `SND_VIRTIO`를 켠다 | virtio 소리 드라이버를 새로 쓴다 | 53 |
| 소리를 앱까지 보내기 | 장치를 읽고 쓰는 코드. 이미지에 `dlopen`이 없으니 정적 NIF나 별도 프로세스가 된다 | 같음 | 54 |
| 메아리 지우기와 끼어들기 | 기계 목소리가 마이크로 다시 들어온다. 실험 2는 메아리가 없다고 가정했다 | 같음 | 54 |
| 끊기지 않는 소리 | 모델이 CPU를 다 쓰는 동안 재야 한다 | 같음. 스레드가 CPU를 옮기지 않는 점도 본다 | 9 |
| 듣기와 말하기 모델 | 리눅스 부품이 아니다. 어디서 돌릴지는 [EVAL 5절](EVAL.md#5-어디서-듣고-말하고-보는가) | 같음 | - |
| 기계 자신의 화면 보기 | 화면을 그리는 `flutter_fb`에서 떠낼 수 있을 것이다(추정). GPU는 필요 없다 | 같음 | 52 |
| 다른 기기의 화면 받기 | 브라우저가 화면을 잡으려면 HTTPS가 필요하다 | 같음 | 33, 52 |
| 카메라 | `MEDIA_SUPPORT`와 UVC 드라이버 | USB부터 새로 쓴다 | 52 |
| 화면을 읽는 모델 | 리눅스 부품이 아니다. 지금 내장 엔진은 글만 받는다 | 같음 | - |

**순서 제안.** ① [EVAL](EVAL.md#5-어디서-듣고-말하고-보는가)의 제안대로 브라우저가 소리와 화면을 잡는 방법으로 먼저 대화를 확인한다. 브라우저는 `localhost`에서 마이크와 화면 공유를 허락하므로 시험은 할 수 있다. 다만 채팅 페이지에 그 기능은 아직 없다. 다른 기기에서 쓰려면 들어오는 TLS(33번)를 먼저 정한다. ② 그다음 linux-min에 USB 오디오를 켜서 기계에 직접 붙인다. NucBox G3에서 쓰는 마이크와 스피커가 USB 오디오 장치라([장치 목록](n100-baremetal.md#1-nucbox-g3-장치-목록)) 가장 짧은 길이다.

## 미정: 정할 질문

| 질문 | 표 | 정할 것 | 고르면 달라지는 것 |
|---|---|---|---|
| Q1 | 11 | 사람이 시키지 않아도 정해진 시각에 일하게 할까? | 하면 예약 기록과 그 일의 승인 방법이 필요하다 |
| Q2 | 21 | 데이터 디스크를 암호화할까? 부팅 때 열쇠는 누가 주나? | 하면 사람 없이 켜지는 부팅과 부딪칠 수 있다 |
| Q3 | 24 | Wi-Fi와 블루투스를 지원할까, 유선과 USB만 쓸까? | 지원하면 펌웨어 파일과 연결 프로그램이 이미지에 들어온다 |
| Q4 | 27 | GPU를 화면, 영상, 추론 중 무엇에 쓸까? | 화면이면 Mesa, 추론이면 큰 사용자 공간 라이브러리가 필요하다 |
| Q5 | 33 | TLS를 기계가 직접 할까, 바깥 프록시에 맡길까? | 직접 하면 인증서를 만들고 믿게 하는 방법이 필요하다 |
| Q6 | 37 | 모르는 사람의 앱도 받을까? 격리는 커널 기능으로 할까? | 받으면 linux-min에서 네임스페이스, cgroup, seccomp를 켜야 한다 |
| Q7 | 47 | 네트워크 시계를 켤까? 어느 서버를 믿을까? | 켜면 틀린 시계는 고쳐지지만 승인이 바깥에 기댄다 |
| Q8 | 52 | 화면 공유는 기계의 화면인가, 다른 기기의 화면인가, 카메라인가? | 기계 화면은 떠내기, 다른 기기는 TLS, 카메라는 드라이버가 먼저다 |
| Q9 | 54 | 소리를 `beam.smp`가 직접 다룰까, 소리 서버를 둘까? 메아리는 누가 지우나? | 소리 서버를 두면 D-Bus 같은 부품이 따라올 수 있다 |
| Q10 | 56 | 업데이트를 이미지 두 벌(A/B)로 할까? 실패하면 저절로 되돌릴까? | [Nerves 방식](base-compare.md)을 가져올지와 부팅 디스크 모양이 달라진다 |

이 밖에 기본 커널(PR #37)도 정해야 한다. 커널이 정해져야 ①의 뜻과 소리 작업의 크기가 정해진다.

## 확인한 방법과 확인하지 못한 것

확인한 방법:

- 저장소의 설정, 스크립트, 코드를 `941676b`에서 읽었다. 줄 번호는 그 커밋 기준이다.
- `/init`의 원본은 서브모듈 [elixir_unikernel `480878f`](https://github.com/bmalum/elixir_unikernel/tree/480878f819d0b0e1e51c65a2243daa71534d6836)의 `init.c`다. 여기에 `builder/init-patches/`를 더해 빌드한다. 줄 번호는 패치 전 기준이다.
- Asterinas는 고정 커밋 `ec5bb9e`의 소스를 읽었다.
- linux-min의 최종 설정은 6.18.68 소스에 `tinyconfig`와 `llmos.config`를 합쳐 계산했다. 리눅스의 `make`가 아니라 Python `kconfiglib`을 썼고, 컴파일러 버전 검사는 고정값으로 넘겼다. 그래서 실제 빌드의 `.config`와 컴파일러 관련 항목은 다를 수 있다.
- 그림 세 개는 Mermaid CLI로 그려서 확인했다.

확인하지 못한 것:

- 새로 빌드하거나 부팅하지 않았다. 측정값은 모두 링크한 문서에서 옮겼다.
- N100 실물에서 랜, USB, 화면이 되는지. 아직 아무도 부팅하지 않았다.
- linux-min에서 소리 설정을 켰을 때의 빌드, 커널 크기, 실제 소리.
- HDMI 소리에 `i915`가 꼭 필요한지, 기계 화면을 `flutter_fb`에서 떠낼 때의 부담.
