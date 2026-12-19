# Flutter로 정의한 화면을 OS에 바로 붙이기

llm-os의 화면(첫 화면과 텍스트 채팅)을 Flutter 앱이 정의하고, 브라우저도 데스크톱 환경도 없이 프레임버퍼에 바로 그리는 방법을 조사하고 시제품을 만들었다(item 603).

**결론.** Flutter Embedder API의 소프트웨어 렌더러로 `/dev/fb0`에 직접 그리는 경로가 지금 Asterinas(`ec5bb9e`)에서 **동작한다**. QEMU에서 부팅하면 커널 uptime 5.6초에 Flutter의 첫 프레임이 나오고, PS/2 키보드로 첫 화면을 고르고 영어·한글로 내장 모델과 대화했다. 커널 쪽은 두 가지를 고쳐야 했다: 소켓의 `FIONREAD`가 없어서 Dart의 소켓 읽기가 무한 루프에 빠졌고(패치 `9012`), 커널 로그 미러가 앱 위에 글자를 덧그렸다(패치 `9011`). 남은 큰 문제는 크기다: Google이 공개하는 임베더용 엔진은 debug(JIT) 빌드뿐이라 initramfs가 16 MB에서 46 MB로 커진다. release(AOT) 엔진을 직접 빌드하면 줄어든다(아래 [남은 일](#남은-일)).

| 첫 화면 | 영어로 대화 | 한글 입력(2벌식) | 한국어 대화 |
|---|---|---|---|
| ![첫 화면](images/flutter-ui-1-home.png) | ![영어](images/flutter-ui-3-english.png) | ![한글 입력](images/flutter-ui-4-hangul-typed.png) | ![한국어](images/flutter-ui-5-korean.png) |

<sub>QEMU 모니터 `screendump`(800x600, 커널이 요청한 해상도 그대로). 2026-12-19, linux-builder(Ryzen 5 7600, KVM), QEMU q35 + OVMF, 게스트 3 GB·3 vCPU, `scripts/mkusb.sh` 이미지를 USB 저장장치로 부팅, 커널은 이 브랜치의 Asterinas(`9001`~`9012`), 내장 엔진 Qwen2.5-0.5B-Instruct Q4_K_M. 키 입력은 모두 QEMU 모니터 `sendkey`(i8042 PS/2 키보드 경로)로 넣었다. 모델의 답은 0.5B 모델의 답이다: 한국어 질문에 질문을 되풀이하기도 한다.</sub>

## 무엇을 원했나

- 화면은 텍스트 채팅이고, 그 화면의 모양과 동작은 Flutter(Dart)가 정의한다.
- 브라우저나 X/Wayland 같은 데스크톱 환경 없이, 부팅하면 OS 레벨에서 바로 그 화면이 보인다.
- 기준 구성: VirtualBox, 3072 MB, 2 vCPU, ICH9, 광 디스크 부팅. 지금 이 구성의 화면은 커널의 텍스트 콘솔이다(아래 왼쪽, 같은 이미지에서 `llmos.ui`를 주지 않고 부팅한 화면).
- 병행 작업(item 602)이 콘솔 부팅 화면, 첫 화면(외부 API 또는 로컬 모델 선택), 텍스트 채팅을 만들고 있다. Flutter 화면은 그 흐름을 이어받을 수 있어야 한다.

<p><img src="images/flutter-ui-0-console-without-ui.png" width="49%" alt="llmos.ui 없이 부팅한 같은 이미지: 커널 텍스트 콘솔"> <img src="images/flutter-ui-2-typed.png" width="49%" alt="Flutter 채팅 화면에서 첫 질문을 입력하는 중"></p>

## 1단계: 경로 비교

먼저 Asterinas `ec5bb9e`(우리 고정 버전) 소스에서 화면·입력 관련으로 무엇이 있는지 확인했다(linux-builder의 패치 적용 트리, `kernel/` 아래 검색).

| 있는 것 | 위치 | 비고 |
|---|---|---|
| `/dev/fb0` | `kernel/core/src/device/fb.rs` | `FBIOGET_VSCREENINFO`/`FSCREENINFO`, `PUTCMAP`, `PAN_DISPLAY`, `BLANK`, **mmap 가능** |
| DRM `/dev/dri/card0` (simpledrm) | `kernel/comps/drm`, `kernel/comps/simpledrm` | dumb buffer(`CREATE_DUMB`/`MAP_DUMB`), `ADDFB`, `SETCRTC`, `DIRTYFB`, connector/plane 조회. **없음**: `ADDFB2`, `PAGE_FLIP`, atomic, PRIME, GPU 렌더 노드 |
| evdev `/dev/input/event*` | `kernel/core/src/device/evdev` | `EVIOCGBIT`/`EVIOCGNAME`/`EVIOCGKEY` 등 |
| i8042 PS/2 키보드·마우스, virtio-input | `kernel/comps/i8042`, `core/comps/virtio/.../input` | QEMU·VirtualBox 기본 키보드가 PS/2 |
| VT의 `KDSETMODE`/`KDSKBMODE` | `kernel/core/src/device/tty/vt` | 그래픽 모드면 VT 콘솔이 글자를 그리지 않음(X 서버가 쓰는 방식) |

그리고 이미지의 성격: `/init`과 `beam.smp`만 있는 정적 이미지라 `/lib`도 동적 로더도 없다. 커널은 동적 ELF를 실행할 수 있으므로(PT_INTERP), 다른 프로세스를 하나 더 두려면 그 프로세스의 libc와 로더를 이미지에 같이 넣으면 된다.

### 경로별 판단

| 경로 | 화면 출력 | Asterinas에서 막히는 지점 | 크기·메모리 | 판단 |
|---|---|---|---|---|
| **A. Embedder API + 소프트웨어 렌더러 → `/dev/fb0`** (채택) | 엔진이 Skia(CPU)로 그린 버퍼를 present 콜백에서 mmap한 fb0에 복사 | 엔진은 glibc 동적 라이브러리(`libflutter_engine.so`가 `libc`/`libm`/`libdl`/`libpthread`만 필요, GLIBC ≥ 2.18). 로더와 glibc를 같이 넣으면 된다. 실제로 막힌 것: 소켓 `FIONREAD` 미구현(→ `9012`), 커널 로그 미러가 화면을 덮음(→ `9011`), `0.0.0.0` 바인드가 루프백을 받지 않음(→ Unix 소켓으로 우회) | +84 MB(압축 전), initramfs +30 MB(gzip). 프로세스 RSS 약 100 MB(debug/JIT) | **동작 확인** |
| A'. 같은 렌더러 → DRM dumb buffer | `CREATE_DUMB`+`ADDFB`+`SETCRTC`, 변경 뒤 `DIRTYFB` | 필요한 ioctl은 모두 있다. 다만 fb0과 DRM이 같은 부트 프레임버퍼를 쓰며 커널 TODO가 "DRM이 넘겨받으면 fb0을 등록하지 않는다"고 한다. 그때 A에서 이쪽으로 옮기면 된다(present 콜백만 바뀜) | A와 같음 | 다음 단계 후보 |
| B. flutter-pi (DRM/KMS + GBM + EGL/GLES) | Mesa(GBM, EGL)로 GPU 또는 llvmpipe 렌더 | GBM/EGL 스택(Mesa, `kms_swrast`/llvmpipe, libdrm) 전체가 필요하고, 페이지 플립(`PAGE_FLIP` 또는 atomic)이 없다. 가상 GPU 드라이버(virtio-gpu, VirtualBox VMSVGA)도 없어 GPU 가속은 어차피 불가 | Mesa+llvmpipe만 수십 MB, 의존 라이브러리 다수 | 커널 작업(페이지 플립, 가능하면 virtio-gpu) 없이는 불가 |
| C. Flutter Linux(GTK) 데스크톱 앱 + X.Org(modesetting, llvmpipe) | Asterinas 0.19가 X.Org를 띄우는 경로 | X 서버, GTK3, fontconfig, 창 관리자 등 일반 데스크톱 스택을 통째로 넣어야 한다. "데스크톱 환경 없이"라는 목표와 어긋난다 | 수백 MB | 제외 |
| D. 다른 임베더(Sony flutter-elinux 등) | Wayland 또는 DRM-GBM/EGLStream 백엔드 | B·C와 같은 그래픽 스택 문제. 장점은 release 엔진을 제공하는 쪽이 있다는 것(아래 [남은 일](#남은-일)) | B와 비슷 | 엔진 바이너리 출처로만 검토 |
| E. Flutter Web + 브라우저 | 지금도 채팅 페이지(`/`)가 있다 | 브라우저 엔진이 필요. 목표와 어긋난다 | — | 제외 |
| F. Elixir가 직접 그리는 텍스트 UI (대안) | BEAM이 tty/fb에 직접 출력 | 추가 프로세스·라이브러리 없음. item 602의 콘솔 화면이 이것이다 | 0 | Flutter가 안 될 때의 대안이자, Flutter 이전 단계의 화면 |

경로 A를 고른 이유: 커널에 이미 있는 것(fb0 mmap, evdev, VT 그래픽 모드)만 쓰고, 사용자 공간도 엔진 하나와 glibc 몇 개로 끝난다. GPU가 없는 가상 머신(VirtualBox, QEMU)에서는 B·C도 결국 CPU로 그리므로 성능상 잃는 것이 없다.

### 그 밖에 확인한 것

- **동적 링크.** 엔진(`libflutter_engine.so`, Google 공개 `linux-x64-embedder`)은 glibc용이다. musl로 다시 빌드하는 길도 있지만 엔진 빌드가 필요하다. 여기서는 Debian bookworm의 glibc(`ld-linux-x86-64.so.2`, `libc.so.6`, `libm.so.6`, `libdl.so.2`, `libpthread.so.0`, 합 3.1 MB)를 `/opt/flutter/lib`에 넣고 로더를 명시해서 실행한다(`ld-linux-x86-64.so.2 --library-path /opt/flutter/lib /opt/flutter/flutter_fb ...`). 이미지에 `/lib64`를 만들지 않으므로 다른 것은 영향을 받지 않는다. Asterinas는 이 방식으로 띄운 glibc 프로세스를 그대로 실행했다.
- **AOT 앱 로딩.** release 모드라면 Dart 코드(`libapp.so`)를 엔진이 자체 ELF 로더(`FlutterEngineCreateAOTData`)로 읽으므로 `dlopen`이 필요 없다. 지금 쓰는 debug 엔진은 JIT로 `kernel_blob.bin`을 읽는다.
- **입력.** i8042 키보드가 `/dev/input/event0`(`i8042_keyboard`)로 보인다. 임베더가 keycode를 US 배열 문자로 바꿔 플랫폼 채널로 보낸다. 입력기(IME)가 없으므로 한글은 앱이 2벌식으로 직접 조합한다(`ui/flutter/lib/hangul.dart`, Shift+Space 또는 한/영·오른쪽 Alt로 전환).
- **폰트.** 엔진에 fontconfig가 없다(의존성이 glibc뿐). 그래서 시스템 폰트가 아니라 앱 에셋으로 폰트를 넣었다: 나눔고딕 Regular·Bold(SIL OFL 1.1, 각 2.0 MB, 한글 11,172자 포함, 빌드 때 받고 체크섬 확인). 커널의 텍스트 콘솔 폰트는 한글을 그리지 못하지만(위 왼쪽 그림의 `echo` 줄), Flutter 화면에서는 문제가 없다.
- **커널 콘솔과의 충돌.** VT의 텍스트 콘솔과 우리 패치 `9006`의 로그 미러가 같은 프레임버퍼에 글자를 쓴다. 임베더가 X 서버처럼 VT를 그래픽 모드(`KDSETMODE KD_GRAPHICS`)로, 키보드를 끔(`KDSKBMODE K_OFF`)으로 바꾸고 끝날 때 되돌린다. `9006` 미러는 VT 모드를 몰라서 계속 그렸기 때문에 `9011`로 미러도 그래픽 모드에서 멈추게 했다.

## 2단계: 시제품

```text
 kernel cmdline: llmos.ui=flutter
 ┌──────────────── beam.smp (Elixir) ────────────────┐
 │ LlmOs.Router ── Bandit 0.0.0.0:8080 (기존)        │
 │             └─ Bandit /tmp/llmos.sock (화면 전용)  │◀──── HTTP (OpenAI 호환 API)
 │ LlmOs.Display ── Port: 실행·로그·재시작           │            │
 └───────────────────────┬───────────────────────────┘            │
                         │ spawn (erl_child_setup)                │
 ┌───────────────────────▼───────────────────────────┐            │
 │ /opt/flutter: ld-linux + glibc + flutter_fb        │            │
 │   libflutter_engine.so (Skia, CPU)                 │            │
 │   flutter_assets: llmos_ui (Dart) ─────────────────┼────────────┘
 │   present → mmap /dev/fb0   keys ← /dev/input/event0│
 └────────────────────────────────────────────────────┘
```

| 부분 | 파일 | 하는 일 |
|---|---|---|
| 임베더 | `native/flutter_fb/flutter_fb.c` (C, 614줄) | 엔진 실행(소프트웨어 렌더러, 자체 플랫폼 태스크 러너), present 콜백에서 fb0으로 복사, evdev 키보드 → `llmos/key` 채널, VT 그래픽 모드 전환·복구. 프레임버퍼가 없으면 PPM 파일로 저장(`--headless --snapshot`), 빌드 호스트에서 앱을 확인할 때 쓴다 |
| 앱 | `ui/flutter/` (Dart) | 첫 화면(누가 답할지), 채팅(스트리밍, Esc 중지), 상태 줄, 2벌식 한글, 라벨 언어는 `x-llmos-lang`을 따른다([UX.md](UX.md)) |
| Elixir | `app/lib/llmos/display.ex` | `llmos.ui=flutter`이고 `/opt/flutter`가 있을 때만 시작. 화면 전용 Unix 소켓 리스너, 프로세스 실행·로그(`LLMOS ui | ...`)·재시작, 20초 뒤 RSS 한 줄 |
| 빌드 | `builder/flutter.Dockerfile`, `scripts/build-flutter-ui.sh`, `scripts/build.sh`의 `UI=flutter` | 엔진(체크섬 고정)·glibc·임베더·앱 번들 → `build/flutter-ui/opt/flutter` → rootfs의 `/opt/flutter` |
| 커널 | `builder/asterinas-patches/9011-*.patch`, `9012-*.patch` | 아래 [Asterinas에서 고친 것](#asterinas에서-고친-것) |

### Elixir 쪽과의 경계

Flutter 화면은 **다른 모든 클라이언트와 같은 HTTP API의 클라이언트**다. 채팅 데이터를 넘기는 별도 프로토콜은 없다. item 602의 콘솔 화면과 Flutter 화면은 같은 API 위의 두 클라이언트이므로, 한쪽 흐름을 다른 쪽이 이어받을 때 맞출 것은 아래 표가 전부다.

| 용도 | 요청 | 상태 |
|---|---|---|
| 상태(누가 답하나, 모델 준비 여부) | `GET /v1/llmos/status` → `engine.status`(`loading`/`ready`/`error`), `engine.model.name`, `engine.model.engine`(`gateway`면 외부 API), `engine.model.upstream` | 기존 |
| 대화 | `POST /v1/chat/completions` `{"messages": [...], "stream": true}` → SSE `data: {choices[0].delta.content}` … `data: [DONE]`, 응답 헤더 `x-llmos-lang` | 기존 |
| 중지 | 연결을 닫는다. 서버가 생성을 멈춘다(`LlmOs.Engine.cancel`) | 기존 |
| 첫 화면 선택을 OS에 알림 | `POST /v1/llmos/backend` `{"backend": "builtin" \| "gateway"}` → 2xx면 전환됨 | **제안**. 지금은 없다(404). 화면은 404를 "이번 부팅은 `llmos.backend=`로 정해져 있음"으로 보여 주고 그대로 대화를 시작한다. item 602가 실행 중 전환을 만들면 이 경로로 맞추면 된다 |

연결 방법은 **Unix 소켓 `/tmp/llmos.sock`**이다. `127.0.0.1:8080`이 아닌 이유:

- Asterinas는 `0.0.0.0` 바인드를 인터페이스 하나(마지막에 등록된 것, NIC가 있으면 NIC)에만 붙인다(업스트림 패치 `0001`과 `kernel/core/src/net/socket/ip/common.rs`의 FIXME). 그래서 같은 기계 안에서 `127.0.0.1:8080`으로 연결하면 **거부(ECONNREFUSED)**되고, NIC 주소(`10.0.2.15:8080`)로는 된다. 게스트 안에서 정적 C 프로그램으로 확인했다.
- NIC가 없는 실기(N100 베어메탈 등)에서도 Unix 소켓은 같다.
- 이 소켓은 이미지 안의 프로세스만 닿으므로 네트워크 포트용 `llmos.api_key`를 적용하지 않는다(`LlmOs.Display.Local`). 테스트: `app/test/display_test.exs`.

키 메시지(`llmos/key` 채널, UTF-8 문자열): `c:<문자>`(시프트 반영된 글자), `k:<이름>`(`Enter`, `Backspace`, `Delete`, 방향키, `Home`, `End`, `PageUp`, `PageDown`, `Escape`, `Tab`, `HanEng`, `Ctrl+<글자>`). 임베더의 표준 입력으로 같은 형식의 줄을 넣어도 된다(`LlmOs.Display.key/1`).

### 측정

같은 커널·같은 initramfs, QEMU(위와 같은 조건).

| 항목 | 값 |
|---|---|
| `/opt/flutter` (압축 전) | 84 MB: 엔진 41.7 MB, `kernel_blob.bin` 26.2 MB, `isolate_snapshot_data` 11.1 MB, 폰트 4.1 MB, glibc 3.1 MB, `icudtl.dat` 0.9 MB, 임베더 60 KB |
| initramfs (gzip) | 15,989,461 B → 46,271,517 B (+30.3 MB) |
| 부팅 → Flutter 첫 프레임 | 커널 uptime 5.61초 (BEAM 시작 4.66초, Flutter 프로세스 시작 4.81초, 모델 준비 5.54초) |
| Flutter 프로세스 RSS | 101–106 MB(부팅 20초 뒤, 여러 번) |
| 게스트 `MemAvailable` | `llmos.ui` 없이 1,709,872 KB, Flutter 화면과 대화 2번 뒤 1,632,136 KB (−76 MB). initramfs가 RAM에 풀리므로 `/opt/flutter` 84 MB는 두 경우 모두 이미 빠져 있다 |
| 렌더링 | 800x600, 소프트웨어 렌더링 후 매 프레임 전체 화면 복사(1.9 MB). 화면이 바뀔 때만 그린다: 위 대화 장면에서 `--stats`로 센 프레임은 5초에 약 10장. 최대 프레임률과 프레임당 시간은 재지 않았다 |

### Asterinas에서 고친 것

| 패치 | 증상 | 원인과 수정 |
|---|---|---|
| `9012-socket-fionread.patch` | 첫 HTTP 응답을 받은 뒤 화면이 더 이상 바뀌지 않았다. 키는 들어오는데(임베더가 센 키 수는 늘었다) 새 프레임이 없고, Dart 타이머도 돌지 않았다 | `/proc/<pid>/task/*/stat`로 보니 `io.flutter.ui` 스레드만 CPU를 100% 쓰고 있었다. `loglevel=info`(커널이 모든 syscall을 기록)로 다시 부팅하니 그 스레드가 `ioctl` + `read`를 끝없이 되풀이했다. Asterinas는 `FIONREAD`를 pipe·tty·inotify에만 구현하고 소켓에는 `ENOTTY`를 돌려준다. Dart VM은 소켓을 읽기 전에 `FIONREAD`로 남은 바이트를 묻기 때문에 읽기 이벤트 루프가 끝나지 않았고, 마이크로태스크가 이벤트 루프를 굶겨 프레임과 타이머가 멈췄다. Unix 스트림 소켓(수신 링버퍼 길이)과 TCP 소켓(`recv_queue`)에 `FIONREAD`를 구현했다 |
| `9011-framebuffer-mirror-pause-in-graphics-mode.patch` | 앱 위에 커널 로그와 `LLMOS ...` 줄이 덧그려졌다 | 우리 `9006` 미러는 VT 모드를 모른다. VT가 그래픽 모드가 되면 미러도 멈추고, 텍스트 모드로 돌아오면 다시 그린다 |

timerfd·eventfd·epoll의 스레드 간 깨우기, Flutter 엔진(fml)이 timerfd를 거는 방식(`TFD_TIMER_ABSTIME`, `it_interval = it_value`, 쉴 때 `TimePoint::Max`)도 의심해서 게스트 안에서 정적 프로그램으로 확인했다. 모두 리눅스와 같게 동작했다.

## 직접 해 보기

x86-64 리눅스 호스트(Docker buildx), [README](../README.md)의 빌드가 되는 환경:

```sh
scripts/build-flutter-ui.sh                  # build/flutter-ui/opt/flutter (처음 한 번 수 분)
UI=flutter scripts/build.sh initramfs        # rootfs에 /opt/flutter 추가
scripts/build.sh kernel-asterinas            # 9011, 9012 포함
EXTRA="llmos.ui=flutter" scripts/mkusb.sh    # GRUB 이미지(커널 명령줄에 llmos.ui=flutter)
QEMU_EXTRA="-monitor unix:$PWD/build/usb/mon.sock,server,nowait" scripts/run-usb.sh
```

QEMU 창(또는 모니터의 `screendump`, `sendkey`)에서 화면을 보고 입력한다. `llmos.ui_stats=1`을 더하면 임베더가 5초마다 프레임·키 수를 로그로 남긴다. 앱만 빌드 호스트에서 확인하려면 `flutter_fb --headless --snapshot /tmp/ui.ppm --exit-after-ms 6000 ...`.

`llmos.ui`를 주지 않으면 `LlmOs.Display`는 시작하지 않고 화면 전용 소켓도 열지 않는다. 기존 콘솔 화면과 웹 채팅은 그대로다(위 왼쪽 그림, 같은 이미지). `UI=flutter` 없이 빌드한 이미지는 이전과 같다.

## 남은 일

1. **release(AOT) 엔진.** 가장 큰 항목. Google은 임베더용 엔진을 debug로만 공개한다(`linux-x64/linux-x64-embedder.zip`; `linux-x64-release/linux-x64-embedder.zip`은 404). release 엔진은 Flutter 엔진 소스를 `--runtime-mode release`로 직접 빌드하거나(GN, 수십 GB·수 시간), release 엔진을 공개하는 임베더 프로젝트의 바이너리를 쓴다. 그러면 `kernel_blob.bin`(26 MB)과 `isolate_snapshot_data`(11 MB)가 AOT `libapp.so`(수 MB)로 바뀌고, 엔진도 작아지며, JIT가 없어 메모리와 CPU가 준다. 이 상태에서 크기를 다시 재야 한다.
2. **VirtualBox 확인.** 기준 구성(VirtualBox, ICH9, 광 디스크)에서는 아직 돌려 보지 않았다. 같은 BIOS GRUB 800x600 프레임버퍼와 PS/2 키보드를 쓰므로 같은 경로일 것으로 보지만, 확인 전이다. `scripts/run-virtualbox.ps1`의 boot.iso에 `UI=flutter` 이미지와 `llmos.ui=flutter` 항목을 넣어야 한다.
3. **실행 중 백엔드 전환.** `POST /v1/llmos/backend`(위 [경계](#elixir-쪽과의-경계))는 제안이다. item 602와 함께 정한다.
4. **DRM으로 옮기기(A').** 커널이 부트 프레임버퍼를 DRM으로 넘기면 fb0이 사라질 수 있다. present 콜백을 dumb buffer + `DIRTYFB`로 바꾸면 된다.
5. **입력.** 마우스(i8042 mouse가 evdev로 보임), 키 반복 속도, US 외 배열. 지금은 키보드 전용 UI다.
6. **0.0.0.0 바인드.** 커널이 `0.0.0.0`을 모든 인터페이스에 열면 `127.0.0.1:8080`도 쓸 수 있다. 지금은 Unix 소켓이 더 단순하고 NIC 유무와 무관해서 그대로 둔다.
7. **Flutter가 안 되는 기계.** 경로 F(Elixir가 그리는 텍스트 UI, item 602)가 그대로 있다. `llmos.ui=flutter`를 주지 않으면 그 화면이다.
