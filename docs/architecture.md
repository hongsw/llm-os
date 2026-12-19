# llm-os 아키텍처 그림

llm-os의 구조를 Mermaid 그림으로 모은 문서다. 그림은 코드와 기존 문서를 읽고 지금 `main`에 있는 것대로 그렸다. 아직 `main`에 없는 것은 **(PR #33 머지 후)** 라고 적었다. 각 부분을 자세히 설명하는 문서는 그림 아래에 링크했다.

- [1. 전체 계층](#1-전체-계층)
- [2. 부팅 순서](#2-부팅-순서)
- [3. 모듈 구성](#3-모듈-구성)
- [4. 백엔드 선택](#4-백엔드-선택)
- [5. 아키텍처별 지원](#5-아키텍처별-지원)

**화면에 대한 결정(2026-12-19).** llm-os의 GUI는 Flutter가 맡는다. 프레임버퍼가 있으면 Flutter가 첫 화면, 백엔드 선택, 채팅을 그리고, Flutter가 뜨지 못하거나 프레임버퍼가 없을 때만 텍스트 콘솔(`LlmOs.Console`)이 화면을 맡는다. 부팅 로그와 로고는 Flutter의 첫 프레임 전까지 콘솔에 그대로 나온다. `llmos.ui=console`을 주면 콘솔로 고정된다. 이 결정은 PR #33에서 구현되므로 아래 그림의 Flutter 부분은 모두 **(PR #33 머지 후)** 다. 지금 `main`의 화면은 텍스트 콘솔이다.

## 1. 전체 계층

아래에서 위로: 기계, 기계 커널(Asterinas), 메모리에 풀린 루트 파일시스템(initramfs), 그 위의 BEAM과 Elixir 앱, 답을 만드는 연산 자원, 사람이 보는 화면이다.

```mermaid
flowchart BT
    subgraph HW["하드웨어 또는 VM"]
      direction LR
      QEMU["QEMU/KVM x86-64"]
      VBOX["VirtualBox 7.2 (BIOS, ICH9)"]
      RV["QEMU virt riscv64 (TCG)"]
      N100["Intel N100 실물 (NucBox G3, USB 부팅)"]
    end

    subgraph K["Asterinas 커널 (ec5bb9e, Linux ABI)"]
      KP["업스트림 패치 0001~0009<br/>+ llm-os 패치 9001~9012<br/>+ riscv64 전용 9101, 9102"]
      KD["드라이버: virtio, NVMe, i8042, framebuffer,<br/>simpledrm, uart, ENA"]
    end

    subgraph IR["initramfs (GRUB이 메모리에 올림)"]
      INIT["/init (elixir_unikernel, 패치 0001 부팅 화면)"]
      REL["Elixir 릴리스 /rel"]
      OPT["/opt/flutter: 임베더, release 엔진, AOT 앱 (PR #33 머지 후)"]
    end

    subgraph APP["beam.smp (정적 링크) + Elixir 앱 LlmOs"]
      API["OpenAI 호환 HTTP API :8080"]
      CORE["Engine · Upstream · Setup · Control · Tools"]
    end

    subgraph ANS["답을 만드는 것 (둘 중 하나)"]
      NIF["llama.cpp NIF (beam.smp 안, 내장 모델)"]
      UP["게이트웨이: 다른 기계의 OpenAI 호환 서버"]
    end

    subgraph UI["화면과 입력"]
      CON["텍스트 콘솔 (LlmOs.Console)"]
      WEB["웹 채팅 페이지 GET /"]
      FL["Flutter GUI (PR #33 머지 후, 기본 화면)"]
    end

    HW --> K --> IR --> APP
    APP --> ANS
    APP --> UI
```

- 커널 패치 목록과 이유: [builder/asterinas-patches/README.md](../builder/asterinas-patches/README.md)
- 무엇이 운영체제의 어느 층에 해당하는가: [LAYERS.md](LAYERS.md)
- 화면 경로 비교와 Flutter 임베더: [flutter-ui.md](flutter-ui.md) (PR #33 머지 후)

## 2. 부팅 순서

VirtualBox 기준 구성(BIOS, 광 디스크의 GRUB ISO, NVMe 데이터 디스크)의 순서다. QEMU `-kernel` 경로는 GRUB 단계가 없고, N100 USB 이미지는 모델을 데이터 디스크 대신 initramfs의 `/models`에 넣는다. 시간은 [virtualbox.md](virtualbox.md#boot-stages)의 v0.2.0 중앙값(호스트에서 첫 시리얼 출력부터 잰 값)이고, Flutter 첫 프레임은 PR #33의 VirtualBox 측정값(게스트 uptime)이다.

```mermaid
sequenceDiagram
    autonumber
    participant FW as 펌웨어 (BIOS/UEFI)
    participant G as GRUB
    participant K as Asterinas 커널
    participant I as /init
    participant B as beam.smp (LlmOs)
    participant E as LlmOs.Engine (llama.cpp)
    participant C as 텍스트 콘솔
    participant F as Flutter GUI (PR #33 머지 후)

    FW->>G: 광 디스크 / USB에서 GRUB
    G->>K: multiboot2 커널 + module2 initramfs, 800x600 프레임버퍼
    K->>K: 드라이버, 프레임버퍼 콘솔 미러(9006), DHCP
    Note over K: OSTD initialized 약 8.9 s
    K->>I: initramfs 풀고 /init 실행
    I->>C: 화면 지우고 llm-os 로고 (init 패치 0001)
    I->>I: 데이터 디스크(NVMe) 찾아 /data 마운트
    I->>B: beam.smp 실행 (약 10.3 s)
    B->>B: NIF 로드, 커널 명령줄과 /data/llmos/setup.json 읽기
    B->>E: 내장 백엔드면 모델 로드 시작
    B->>B: Bandit :8080 (약 14.1 s)
    B->>F: /opt/flutter와 /dev/fb0가 있으면 flutter_fb 실행
    F->>F: 첫 프레임 (VirtualBox uptime 4.4~4.9 s, release 엔진), VT를 graphics 모드로
    Note over C,F: 첫 프레임 전까지 부팅 로그와 로고는 콘솔에 보인다
    E-->>B: 모델 준비 (약 27.4 s, 0.5B)
    alt 저장된 선택이 없다
      F->>B: 첫 화면에서 고른 백엔드 POST /v1/llmos/setup
      C->>C: (Flutter가 없으면) 콘솔 첫 화면에서 1 또는 2
    end
    F->>B: 채팅 POST /v1/chat/completions (SSE)
```

- 부팅 화면과 콘솔 첫 화면: [console.md](console.md)
- 부팅 단계별 시간: [virtualbox.md](virtualbox.md#boot-stages)

## 3. 모듈 구성

`LlmOs.Application`이 띄우는 것과 그 사이의 호출이다. 화면들은 모두 같은 HTTP API의 클라이언트다. Flutter 화면은 별도 OS 프로세스이고, 네트워크가 아니라 Unix 소켓 `/tmp/llmos.sock`으로 같은 라우터에 붙는다. Asterinas가 `0.0.0.0` 바인드를 마지막 인터페이스 하나에만 붙여서 게스트 안에서 `127.0.0.1:8080`이 거부되기 때문이다.

```mermaid
flowchart LR
    subgraph IN["입력 장치"]
      KBD["i8042 PS/2 키보드"]
      SER["시리얼 ttyS0"]
      NET["NIC (virtio-net)"]
    end

    subgraph KERN["커널이 내놓는 것"]
      TTY1["/dev/tty1 (VT 키 입력)"]
      EV["/dev/input/event0 (evdev)"]
      FB["/dev/fb0 (800x600, 32bpp)"]
    end

    subgraph BEAM["beam.smp"]
      ROUTER["LlmOs.Router<br/>/v1/chat/completions · /v1/models<br/>/v1/llmos/status · tools · approvals"]
      SETUPAPI["LlmOs.SetupApi<br/>GET/POST /v1/llmos/setup<br/>(PR #33 머지 후)"]
      SETUP["LlmOs.Setup<br/>setup.json, upstream_api_key"]
      ENGINE["LlmOs.Engine"]
      NATIVE["LlmOs.Native (Rust NIF)<br/>llama.cpp, tty"]
      GW["LlmOs.Gateway + LlmOs.Upstream"]
      CTRL["LlmOs.Control · ToolLoop · Tools"]
      CONSOLE["LlmOs.Console + LineEditor"]
      CHAT["LlmOs.Chat"]
      DISPLAY["LlmOs.Display (PR #33 머지 후)"]
      SOCK["Bandit on /tmp/llmos.sock<br/>(LlmOs.Display.Local, PR #33 머지 후)"]
      BANDIT["Bandit :8080"]
    end

    subgraph FLUTTER["Flutter 프로세스 (PR #33 머지 후)"]
      FLFB["flutter_fb (C 임베더)<br/>소프트웨어 렌더러"]
      DART["llmos_ui (Dart)<br/>첫 화면 · 채팅 · 한글 조합"]
    end

    NET --> BANDIT --> ROUTER
    ROUTER --> ENGINE --> NATIVE
    ROUTER --> GW
    ROUTER --> CTRL
    ROUTER --> SETUPAPI --> SETUP
    KBD --> TTY1 --> CONSOLE
    SER --> CONSOLE
    CONSOLE --> CHAT --> ENGINE
    CHAT --> GW
    CONSOLE --> SETUP
    DISPLAY -->|"Port, stdin/stdout"| FLFB
    KBD --> EV --> FLFB
    FLFB -->|"memcpy"| FB
    FLFB <--> DART
    DART -->|"HTTP over Unix socket"| SOCK --> ROUTER
```

| 경계 | 무엇이 오가나 |
|---|---|
| 웹 페이지·외부 클라이언트 → `:8080` | OpenAI 호환 JSON/SSE. `llmos.api_key`가 있으면 Bearer 필요 |
| 콘솔 → `LlmOs.Chat` | 같은 BEAM 안의 함수 호출 |
| Flutter → `/tmp/llmos.sock` (PR #33 머지 후) | 같은 HTTP API. 소켓은 이미지 안의 프로세스만 닿으므로 API 키를 묻지 않는다 |
| `LlmOs.Display` → `flutter_fb` (PR #33 머지 후) | 프로세스 시작·재시작, 로그 줄. 채팅 데이터는 지나지 않는다 |
| `flutter_fb` → 커널 | `/dev/fb0` mmap, evdev 읽기, VT `KDSETMODE`/`KDSKBMODE` |

## 4. 백엔드 선택

답을 내는 쪽은 내장 모델(llama.cpp NIF)과 게이트웨이(다른 기계의 OpenAI 호환 서버) 둘 중 하나다. 커널 명령줄이 가장 우선하고, 없으면 데이터 디스크에 저장된 선택을 쓰며, 그것도 없으면 첫 화면에서 묻는다. 고른 것은 바로 적용된다(`LlmOs.Application.apply_backend/0`).

```mermaid
flowchart TD
    START(["부팅"]) --> CMD{"커널 명령줄에<br/>llmos.backend= 또는 llmos.upstream=?"}
    CMD -->|있다| FIXED["그 설정으로 고정<br/>(저장된 선택은 무시, setup API는 409)"]
    CMD -->|없다| SAVED{"/data/llmos/setup.json?"}
    SAVED -->|있다| USE["저장된 backend, model, upstream 사용"]
    SAVED -->|"없다 (또는 llmos.setup=1)"| FIRST["첫 화면"]

    FIRST --> WHO{"어느 화면?"}
    WHO -->|"Flutter (PR #33 머지 후)"| FPOST["POST /v1/llmos/setup<br/>Unix 소켓이라 토큰 없이 허가"]
    WHO -->|"콘솔"| CPICK["1 API: URL, 키, 모델 선택<br/>2 내장: 데이터 디스크의 .gguf"]
    FPOST --> SAVE
    CPICK --> SAVE

    SAVE["LlmOs.Setup.save<br/>setup.json + upstream_api_key(0600), fsync"]
    SAVE --> DISK{"데이터 볼륨이 있나?"}
    DISK -->|있다| PERSIST["다음 부팅에도 유지"]
    DISK -->|없다| VOLATILE["이번 부팅에만 적용<br/>(API 키는 파일로만 읽으므로 받지 않음)"]

    USE --> APPLY
    FIXED --> APPLY
    PERSIST --> APPLY
    VOLATILE --> APPLY
    APPLY{"backend"} -->|builtin| LOCAL["LlmOs.Engine 시작<br/>llama.cpp가 /data/models/*.gguf 로드"]
    APPLY -->|gateway| REMOTE["엔진 정지, 요청마다<br/>LlmOs.Upstream이 업스트림으로 전달"]
```

네트워크에서 오는 `POST /v1/llmos/setup`은 admin token(`x-llmos-admin-token`, 도구 변경 승인과 같은 것)이 있어야 한다(PR #33 머지 후). 열린 포트로 업스트림 주소와 키를 바꾸지 못하게 하기 위해서다.

- 첫 화면, 저장 형식, `/setup`: [console.md](console.md#first-screen-and-the-saved-choice)
- 게이트웨이 설정: `LlmOs.Upstream` 모듈 문서, [gates/gate5-gateway.md](gates/gate5-gateway.md)

## 5. 아키텍처별 지원

같은 Asterinas 커밋(`ec5bb9e`)을 쓴다. "있음"은 커널에 드라이버가 있고 그 환경에서 확인한 것, "없음"은 드라이버가 없는 것이다.

```mermaid
flowchart LR
    SRC["같은 소스<br/>Asterinas ec5bb9e + Elixir 앱"]
    SRC --> X86["x86-64 이미지<br/>llama.cpp NIF 포함"]
    SRC --> RVI["riscv64 이미지<br/>NIF는 add/echo만, 게이트웨이 전용"]
    X86 --> Q["QEMU/KVM: 내장·게이트웨이"]
    X86 --> V["VirtualBox 7.2: 내장·게이트웨이"]
    X86 --> N["N100 실물: 부팅·화면·0.5B selftest까지"]
    RVI --> R["QEMU virt (TCG): 게이트웨이"]
```

| | x86-64 QEMU/KVM | x86-64 VirtualBox 7.2 | riscv64 QEMU `virt` | Intel N100 실물 (NucBox G3) |
|---|---|---|---|---|
| 부팅 | `-kernel` 또는 GRUB ISO/USB | BIOS GRUB ISO (UEFI는 Hyper-V 아래에서 실패) | `-kernel` | UEFI GRUB USB (QEMU+OVMF에서 확인, 실물은 아직) |
| 커널 패치 | 9001~9012 | 9001~9012 (9002~9010이 VirtualBox용) | 9004, 9007 빼고 + 9101, 9102 | x86과 같음 |
| 네트워크 | virtio-net | virtio-net (INTx 폴백, 9004) | virtio-net (mmio) | **없음** (I226-V `igc` 드라이버 없음) |
| 저장장치 | NVMe 데이터 디스크 (`scripts/run.sh` 기본) | NVMe 데이터 디스크 | 미확인 | NVMe는 있지만 Windows 디스크라 쓰지 않음. USB 저장장치 **없음** → 모델을 initramfs에 |
| 화면 | 프레임버퍼 800x600 | 프레임버퍼 800x600 | ramfb (9101) | 프레임버퍼 |
| 키보드 | i8042, virtio-input | i8042 | 미확인 | **없음** (xHCI·USB HID 없음. 펌웨어 USB 레거시 흉내는 미확인) |
| 내장 모델 | 있음 | 있음 (검증은 0.5B) | 없음 (NIF에 llama.cpp 없음) | 0.5B (initramfs 안) |
| 게이트웨이 | 있음 | 있음 | 있음 | 랜이 없어 안 됨 |
| Flutter GUI (PR #33 머지 후) | 확인 | 확인 | 없음 (x86-64 엔진만) | 미확인 (입력 장치가 없음) |

- riscv64: [riscv.md](riscv.md)
- N100 실물: [n100-baremetal.md](n100-baremetal.md)
- VirtualBox: [virtualbox.md](virtualbox.md)
- 하드웨어 일반: [hardware.md](hardware.md)
