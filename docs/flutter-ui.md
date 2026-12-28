# Flutter로 정의한 화면을 OS에 바로 붙이기

llm-os의 화면(첫 화면과 텍스트 채팅)을 Flutter 앱이 정의하고, 브라우저도 데스크톱 환경도 없이 프레임버퍼에 바로 그리는 방법을 조사하고 시제품을 만들었다(item 603).

**주인 결정(2026-12-19): llm-os의 GUI는 Flutter가 맡는다.** 이 PR부터 Flutter 화면이 기본이다. 이미지에 `/opt/flutter`가 있고 프레임버퍼가 있으면 Flutter가 첫 화면, 백엔드 선택, 채팅을 그린다. 부팅 로그와 로고는 Flutter의 첫 프레임 전까지 텍스트 콘솔에 그대로 보인다. Flutter가 프레임 없이 세 번 연달아 죽거나 프레임버퍼가 없으면 텍스트 콘솔(PR #34, [console.md](console.md))이 화면이다. `llmos.ui=console`로 부팅하면 콘솔로 고정된다. 전체 구조 그림은 [architecture.md](architecture.md)(PR #35)에 있다.

**결론.** Flutter Embedder API의 소프트웨어 렌더러로 `/dev/fb0`에 직접 그리는 경로가 지금 Asterinas(`ec5bb9e`)에서 **동작한다**. VirtualBox 기준 구성(3072 MB, 2 vCPU, ICH9, 광 디스크 부팅, NVMe 데이터 디스크)에서 커널 명령줄에 아무것도 더하지 않고 부팅하면 게스트 uptime **4.38초**에 Flutter의 첫 프레임이 나오고, PS/2 키보드로 첫 화면을 고르고 영어·한글로 내장 모델과 대화했다(아래 [VirtualBox](#virtualbox-기준-구성에서-확인)). 커널 쪽은 두 가지를 고쳐야 했다: 소켓의 `FIONREAD`가 없어서 Dart의 소켓 읽기가 무한 루프에 빠졌고(패치 `9012`), 커널 로그 미러가 앱 위에 글자를 덧그렸다(패치 `9011`). Google은 임베더용 엔진을 debug(JIT)로만 공개해서 처음에는 initramfs가 16.0 MB에서 46.3 MB가 됐다. release(AOT) 엔진을 소스에서 직접 빌드해(약 15분) **27.8 MB**로 줄였고, 화면 프로세스의 메모리도 약 100 MB에서 25 MB로 줄었다(아래 [release AOT 엔진](#release-aot-엔진)).

| 첫 화면 | 영어로 대화 | 한글 입력(2벌식) | 한국어 대화 |
|---|---|---|---|
| ![첫 화면](images/flutter-ui-1-home.png) | ![영어](images/flutter-ui-3-english.png) | ![한글 입력](images/flutter-ui-4-hangul-typed.png) | ![한국어](images/flutter-ui-5-korean.png) |

<sub>위 네 장은 처음 시제품(debug 엔진, `llmos.ui=flutter`)의 QEMU 모니터 `screendump`(800x600, 커널이 요청한 해상도 그대로). 2026-12-19, linux-builder(Ryzen 5 7600, KVM), QEMU q35 + OVMF, 게스트 3 GB·3 vCPU, `scripts/mkusb.sh` 이미지를 USB 저장장치로 부팅, 커널은 이 브랜치의 Asterinas(`9001`~`9012`), 내장 엔진 Qwen2.5-0.5B-Instruct Q4_K_M. 키 입력은 모두 QEMU 모니터 `sendkey`(i8042 PS/2 키보드 경로)로 넣었다. 모델의 답은 0.5B 모델의 답이다: 한국어 질문에 질문을 되풀이하기도 한다.</sub>

## 무엇을 원했나

- 화면은 텍스트 채팅이고, 그 화면의 모양과 동작은 Flutter(Dart)가 정의한다.
- 브라우저나 X/Wayland 같은 데스크톱 환경 없이, 부팅하면 OS 레벨에서 바로 그 화면이 보인다.
- 기준 구성: VirtualBox, 3072 MB, 2 vCPU, ICH9, 광 디스크 부팅. 이 작업 전 이 구성의 화면은 커널의 텍스트 콘솔이었다(아래 왼쪽, 같은 이미지를 Flutter 없이 부팅한 화면).
- 병행 작업(item 602)이 콘솔 부팅 화면, 첫 화면(외부 API 또는 로컬 모델 선택), 텍스트 채팅을 만들고 있다. Flutter 화면은 그 흐름을 이어받을 수 있어야 한다.

<p><img src="images/flutter-ui-0-console-without-ui.png" width="49%" alt="Flutter 없이 부팅한 같은 이미지: 커널 텍스트 콘솔"> <img src="images/flutter-ui-2-typed.png" width="49%" alt="Flutter 채팅 화면에서 첫 질문을 입력하는 중"></p>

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
| **A. Embedder API + 소프트웨어 렌더러 → `/dev/fb0`** (채택) | 엔진이 Skia(CPU)로 그린 버퍼를 present 콜백에서 mmap한 fb0에 복사 | 엔진은 glibc 동적 라이브러리(`libflutter_engine.so`가 `libc`/`libm`/`libdl`/`libpthread`만 필요, GLIBC ≥ 2.18). 로더와 glibc를 같이 넣으면 된다. 실제로 막힌 것: 소켓 `FIONREAD` 미구현(→ `9012`), 커널 로그 미러가 화면을 덮음(→ `9011`), `0.0.0.0` 바인드가 루프백을 받지 않음(→ Unix 소켓으로 우회) | release(AOT): +28 MB(압축 전), initramfs +11.7 MB(gzip), 프로세스 RSS 약 25 MB. debug(JIT)였을 때 +84 MB, +30.3 MB, 약 100 MB | **동작 확인, 기본 화면** |
| A'. 같은 렌더러 → DRM dumb buffer | `CREATE_DUMB`+`ADDFB`+`SETCRTC`, 변경 뒤 `DIRTYFB` | 필요한 ioctl은 모두 있다. 다만 fb0과 DRM이 같은 부트 프레임버퍼를 쓰며 커널 TODO가 "DRM이 넘겨받으면 fb0을 등록하지 않는다"고 한다. 그때 A에서 이쪽으로 옮기면 된다(present 콜백만 바뀜) | A와 같음 | 다음 단계 후보 |
| B. flutter-pi (DRM/KMS + GBM + EGL/GLES) | Mesa(GBM, EGL)로 GPU 또는 llvmpipe 렌더 | GBM/EGL 스택(Mesa, `kms_swrast`/llvmpipe, libdrm) 전체가 필요하고, 페이지 플립(`PAGE_FLIP` 또는 atomic)이 없다. 가상 GPU 드라이버(virtio-gpu, VirtualBox VMSVGA)도 없어 GPU 가속은 어차피 불가 | Mesa+llvmpipe만 수십 MB, 의존 라이브러리 다수 | 커널 작업(페이지 플립, 가능하면 virtio-gpu) 없이는 불가 |
| C. Flutter Linux(GTK) 데스크톱 앱 + X.Org(modesetting, llvmpipe) | Asterinas 0.19가 X.Org를 띄우는 경로 | X 서버, GTK3, fontconfig, 창 관리자 등 일반 데스크톱 스택을 통째로 넣어야 한다. "데스크톱 환경 없이"라는 목표와 어긋난다 | 수백 MB | 제외 |
| D. 다른 임베더(Sony flutter-elinux 등) | Wayland 또는 DRM-GBM/EGLStream 백엔드 | B·C와 같은 그래픽 스택 문제. 장점은 release 엔진을 제공하는 쪽이 있다는 것(아래 [남은 일](#남은-일)) | B와 비슷 | 엔진 바이너리 출처로만 검토 |
| E. Flutter Web + 브라우저 | 지금도 채팅 페이지(`/`)가 있다 | 브라우저 엔진이 필요. 목표와 어긋난다 | — | 제외 |
| F. Elixir가 직접 그리는 텍스트 UI (대안) | BEAM이 tty/fb에 직접 출력 | 추가 프로세스·라이브러리 없음. item 602(PR #34)의 콘솔 화면이 이것이다 | 0 | Flutter가 안 될 때의 대체 화면(`llmos.ui=console`로 고정 가능) |

경로 A를 고른 이유: 커널에 이미 있는 것(fb0 mmap, evdev, VT 그래픽 모드)만 쓰고, 사용자 공간도 엔진 하나와 glibc 몇 개로 끝난다. GPU가 없는 가상 머신(VirtualBox, QEMU)에서는 B·C도 결국 CPU로 그리므로 성능상 잃는 것이 없다.

### 그 밖에 확인한 것

- **동적 링크.** 엔진(`libflutter_engine.so`, Google 공개 `linux-x64-embedder`)은 glibc용이다. musl로 다시 빌드하는 길도 있지만 엔진 빌드가 필요하다. 여기서는 Debian bookworm의 glibc(`ld-linux-x86-64.so.2`, `libc.so.6`, `libm.so.6`, `libdl.so.2`, `libpthread.so.0`, 합 3.1 MB)를 `/opt/flutter/lib`에 넣고 로더를 명시해서 실행한다(`ld-linux-x86-64.so.2 --library-path /opt/flutter/lib /opt/flutter/flutter_fb ...`). 이미지에 `/lib64`를 만들지 않으므로 다른 것은 영향을 받지 않는다. Asterinas는 이 방식으로 띄운 glibc 프로세스를 그대로 실행했다.
- **AOT 앱 로딩.** release 엔진은 Dart 코드(`/opt/flutter/app.so`)를 자체 ELF 로더(`FlutterEngineCreateAOTData`)로 읽으므로 `dlopen`이 필요 없다. 임베더는 `--aot app.so`로 받고, `LlmOs.Display`는 `app.so`가 있으면 이 인자를 붙인다. debug 엔진은 JIT로 `kernel_blob.bin`을 읽는다.
- **입력.** i8042 키보드가 `/dev/input/event0`(`i8042_keyboard`)로 보인다. 임베더가 keycode를 US 배열 문자로 바꿔 플랫폼 채널로 보낸다. 입력기(IME)가 없으므로 한글은 앱이 2벌식으로 직접 조합한다(`ui/flutter/lib/hangul.dart`, Shift+Space 또는 한/영·오른쪽 Alt로 전환).
- **폰트.** 엔진에 fontconfig가 없다(의존성이 glibc뿐). 그래서 시스템 폰트가 아니라 앱 에셋으로 폰트를 넣었다: 나눔고딕 Regular·Bold(SIL OFL 1.1, 각 2.0 MB, 한글 11,172자 포함, 빌드 때 받고 체크섬 확인). 커널의 텍스트 콘솔 폰트는 한글을 그리지 못하지만(위 왼쪽 그림의 `echo` 줄), Flutter 화면에서는 문제가 없다.
- **커널 콘솔과의 충돌.** VT의 텍스트 콘솔과 우리 패치 `9006`의 로그 미러가 같은 프레임버퍼에 글자를 쓴다. 임베더가 X 서버처럼 VT를 그래픽 모드(`KDSETMODE KD_GRAPHICS`)로, 키보드를 끔(`KDSKBMODE K_OFF`)으로 바꾸고 끝날 때 되돌린다. 바꾸는 시점은 **첫 프레임을 그리기 직전**이라, 그때까지는 부팅 로그와 로고가 보인다. `9006` 미러는 VT 모드를 몰라서 계속 그렸기 때문에 `9011`로 미러도 그래픽 모드에서 멈추게 했다. 텍스트 콘솔(`LlmOs.Console`)은 그동안 시리얼에서 계속 돈다. VT 키보드가 꺼져 있으므로 키 입력이 두 화면에 같이 들어가지 않는다.

## 2단계: 시제품

```text
 /opt/flutter와 /dev/fb0가 있으면 (llmos.ui=console이면 끔)
 ┌──────────────── beam.smp (Elixir) ────────────────┐
 │ LlmOs.Router ── Bandit 0.0.0.0:8080 (기존)        │
 │             └─ Bandit /tmp/llmos.sock (화면 전용)  │◀──── HTTP (OpenAI 호환 API)
 │ LlmOs.Display ── Port: 실행·로그·재시작           │            │
 └───────────────────────┬───────────────────────────┘            │
                         │ spawn (erl_child_setup)                │
 ┌───────────────────────▼───────────────────────────┐            │
 │ /opt/flutter: ld-linux + glibc + flutter_fb        │            │
 │   libflutter_engine.so (release, Skia, CPU)        │            │
 │   app.so: llmos_ui (Dart, AOT) ────────────────────┼────────────┘
 │   present → mmap /dev/fb0   keys ← /dev/input/event0│
 └────────────────────────────────────────────────────┘
```

| 부분 | 파일 | 하는 일 |
|---|---|---|
| 임베더 | `native/flutter_fb/flutter_fb.c` (C) | 엔진 실행(소프트웨어 렌더러, 자체 플랫폼 태스크 러너, `--aot`로 AOT ELF), present 콜백에서 fb0으로 복사, evdev 키보드 → `llmos/key` 채널, 첫 프레임에서 VT 그래픽 모드 전환·끝날 때 복구. 프레임버퍼가 없으면 PPM 파일로 저장(`--headless --snapshot`), 빌드 호스트에서 앱을 확인할 때 쓴다 |
| 앱 | `ui/flutter/` (Dart) | 첫 화면(누가 답할지, 고르면 `POST /v1/llmos/setup`으로 저장), 채팅(스트리밍, Esc 중지), 상태 줄, 2벌식 한글, 라벨 언어는 `x-llmos-lang`을 따른다([UX.md](UX.md)) |
| Elixir | `app/lib/llmos/display.ex`, `app/lib/llmos/setup_api.ex` | `/opt/flutter`와 프레임버퍼가 있으면 시작(`llmos.ui=console`이면 안 함). 화면 전용 Unix 소켓 리스너, 프로세스 실행·로그(`LLMOS ui | ...`)·재시작(첫 프레임 없이 세 번 죽으면 멈추고 콘솔이 화면), 20초 뒤 RSS 한 줄. 백엔드 선택 API(`LlmOs.SetupApi`) |
| 빌드 | `scripts/build-flutter-engine.sh`, `builder/flutter.Dockerfile`, `scripts/build-flutter-ui.sh`, `scripts/build.sh`(`UI` 기본값 `flutter`, `UI=none`이면 뺌) | release 엔진(소스 빌드)·glibc·임베더·AOT 앱 → `build/flutter-ui/opt/flutter` → rootfs의 `/opt/flutter`. release 엔진이 없으면 Google의 debug 엔진(체크섬 고정)과 JIT 번들 |
| 커널 | `builder/asterinas-patches/9011-*.patch`, `9012-*.patch` | 아래 [Asterinas에서 고친 것](#asterinas에서-고친-것) |

### Elixir 쪽과의 경계

Flutter 화면은 **다른 모든 클라이언트와 같은 HTTP API의 클라이언트**다. 채팅 데이터를 넘기는 별도 프로토콜은 없다. item 602의 콘솔 화면과 Flutter 화면은 같은 API 위의 두 클라이언트이므로, 한쪽 흐름을 다른 쪽이 이어받을 때 맞출 것은 아래 표가 전부다.

| 용도 | 요청 | 상태 |
|---|---|---|
| 상태(누가 답하나, 모델 준비 여부) | `GET /v1/llmos/status` → `engine.status`(`loading`/`ready`/`error`), `engine.model.name`, `engine.model.engine`(`gateway`면 외부 API), `engine.model.upstream` | 기존 |
| 대화 | `POST /v1/chat/completions` `{"messages": [...], "stream": true}` → SSE `data: {choices[0].delta.content}` … `data: [DONE]`, 응답 헤더 `x-llmos-lang` | 기존 |
| 중지 | 연결을 닫는다. 서버가 생성을 멈춘다(`LlmOs.Engine.cancel`) | 기존 |
| 백엔드 선택 읽기 | `GET /v1/llmos/setup` → `{"needed", "configured_by": "cmdline"\|"saved"\|null, "current": {"backend","upstream","model","lang","tz"}, "has_api_key", "models": [...], "timezones": [...], "lang"}`. API 키는 돌려주지 않는다. 시간대(`tz`, `timezones`)는 [timezone](timezone.ko.md), 첫 화면의 언어(`lang`)는 [language](language.ko.md) | 이 PR. item 602 워커와 맞춘 모양 |
| 백엔드 선택 저장·전환 | `POST /v1/llmos/setup` `{"backend": "builtin", "model"?}` 또는 `{"backend": "gateway", "upstream", "model"?, "api_key"?, "lang"?}` → 200 `{"saved", "applies": "now", "current"}`. 400 잘못된 값(또는 데이터 볼륨 없이 `api_key`), 403 네트워크에서, 또는 로컬이라도 새 주소나 키를 admin token 없이, 503 감사 줄을 못 씀, 409 커널 명령줄이 정함 | 이 PR. `LlmOs.Setup.change/3`과 `LlmOs.Application.apply_backend/0`을 그대로 쓴다. 콘솔 첫 화면과 같은 `setup.json`이라 한쪽에서 고른 것이 다른 쪽과 다음 부팅에 그대로 보인다 |

연결 방법은 **Unix 소켓 `/tmp/llmos.sock`**이다. `127.0.0.1:8080`이 아닌 이유:

- Asterinas는 `0.0.0.0` 바인드를 인터페이스 하나(마지막에 등록된 것, NIC가 있으면 NIC)에만 붙인다(업스트림 패치 `0001`과 `kernel/core/src/net/socket/ip/common.rs`의 FIXME). 그래서 같은 기계 안에서 `127.0.0.1:8080`으로 연결하면 **거부(ECONNREFUSED)**되고, NIC 주소(`10.0.2.15:8080`)로는 된다. 게스트 안에서 정적 C 프로그램으로 확인했다.
- NIC가 없는 실기(N100 베어메탈 등)에서도 Unix 소켓은 같다.
- 이 소켓은 이미지 안의 프로세스만 닿으므로 네트워크 포트용 `llmos.api_key`를 적용하지 않는다(`LlmOs.Display.Local`). 대신 `LlmOs.Display`가 화면을 띄울 때 환경 변수로 준 `LLMOS_APP_TOKEN`을 요청마다 보낸다. 없으면 401이다. 홈 화면의 토큰으로 온 `POST /v1/llmos/setup`은 내장 엔진으로 돌아가기, 저장된 주소 그대로, 모델·언어·시간대만 바꾸기를 토큰 없이 허가한다. 새 게이트웨이 주소나 키는 로컬에서도 토큰이 있어야 한다([setup-approval](setup-approval.ko.md)). 네트워크에서 온 것은 admin token(`x-llmos-admin-token`, 도구 변경 승인과 같은 것)이 있어야 한다. item 602 워커와는 처음에 "`llmos.api_key`가 있으면 허가"로 정했는데, API 키는 채팅 클라이언트와 공유되므로 rebase 뒤 main에 들어온 admin token으로 바꿨다. 테스트: `app/test/display_test.exs`, `app/test/setup_api_test.exs`.
- 첫 화면에서 고르는 것은 내장 모델과 게이트웨이 둘이다. 게이트웨이 주소와 키는 아직 Flutter 화면에서 입력하지 않는다. 저장된 주소가 없으면 화면이 "콘솔의 `/setup`에서 한 번 입력하라"고 알리고 지금 백엔드로 대화를 시작한다.

키 메시지(`llmos/key` 채널, UTF-8 문자열): `c:<문자>`(시프트 반영된 글자), `k:<이름>`(`Enter`, `Backspace`, `Delete`, 방향키, `Home`, `End`, `PageUp`, `PageDown`, `Escape`, `Tab`, `HanEng`, `Ctrl+<글자>`). 임베더의 표준 입력으로 같은 형식의 줄을 넣어도 된다(`LlmOs.Display.key/1`).

기계가 스스로 만든 API 키(`llmos.api_key_auto=1`, [first-boot-key](first-boot-key.ko.md) 4절)만은 HTTP가 아니라 표준입출력으로 오간다. 소켓은 앱도 읽을 수 있기 때문이다. BEAM이 홈 화면에 `a:<키> disk|memory`(만들 수 없었으면 `a:`)를 보내고, 채팅에 `/key`나 `/key new`를 치면 화면이 `llmos-req:key`, `llmos-req:key new`를 출력한다. BEAM이 6초 안에 답하지 않으면 화면은 보여 줄 키가 없거나 바뀌지 않았다고 알린다. `a:` 줄은 출력하지 않는다. 출력하면 직렬 로그에 남는다.

### 채팅의 명령

Flutter 채팅의 명령은 `/key`와 `/key new`뿐이다. 첫 낱말이 `/`와 영문자만으로 된 줄인데 이 둘이 아니면(`/kye`, `/key old`, 콘솔에만 있는 `/setup`) **보내지 않는다.** 잘못 친 명령이 모델이나 외부 API로 나가지 않게 하려는 것이다.

- 입력 줄 위에 화면 언어로 안내한다. 쓸 수 있는 명령과, 그래도 보내는 방법을 적는다. 친 줄은 그대로 남아 고칠 수 있다. Enter를 다시 쳐도 나가지 않는다.
- 안내는 화면에만 있고 대화 기록에 들어가지 않는다. 다음 줄을 보내거나, 명령이 통하거나, 첫 화면으로 나가면 사라진다.
- 첫 낱말에 `/`가 더 있거나 다른 글자가 섞이면(`/etc/hosts가 뭐야`, `/usr가 뭐야`, `/usr/`) 보통 메시지다. `/` 하나만 친 줄도 그렇다.
- `/usr` 한 낱말이나 `/usr is what?`를 묻고 싶으면 **앞에 말을 붙인다**(`what is /usr`). 앞의 빈칸은 두 화면 모두 무시하므로 쓸 수 없다.
- 텍스트 콘솔은 더 넓게 막는다. `/`로 시작하는 줄은 모두 명령으로 보고, 모르는 것이면 도움말을 보여 준다. `/etc/hosts가 뭐야`도 거기서는 나가지 않는다. 앞에 말을 붙이는 방법은 두 화면에서 똑같이 통한다.
- 브라우저의 채팅 페이지(`/`)와 HTTP API에는 명령이 없다. `/kye`도 보통 메시지다.

### 측정

| 항목 | debug 엔진(JIT, Google 배포본) | release 엔진(AOT, 소스 빌드) |
|---|---|---|
| `/opt/flutter` (압축 전) | 84 MB: 엔진 41.7 MB, `kernel_blob.bin` 26.2 MB, `isolate_snapshot_data` 11.1 MB, 폰트 4.1 MB, glibc 3.1 MB, `icudtl.dat` 0.9 MB, 임베더 60 KB | **28 MB**: 엔진 17.6 MB(strip), `app.so` 2.9 MB, 폰트 등 에셋 4.2 MB, glibc 3.1 MB, `icudtl.dat` 0.9 MB, 임베더 64 KB |
| initramfs (gzip) | 46,310,065 B | **27,778,518 B** |
| 같은 트리에서 Flutter를 뺀 initramfs(`UI=none`) | 16,039,496 B | 16,039,496 B |
| Flutter 첫 프레임 (VirtualBox 기준 구성, 게스트 uptime) | 8.56 s, 8.90 s (2회) | **4.38 s**, 4.86 s (2회; 첫 회는 Flutter 프로세스 시작 4.14 s → 0.24 s 뒤) |
| Flutter 프로세스 RSS (시작 20초 뒤) | 100,220 KB, 101,796 KB (VirtualBox), 101–106 MB (QEMU) | **24,872 KB**, 24,880 KB |

모두 2026-12-19, rebase한 이 브랜치(main `7e081de` 위), 같은 커널(`9001`~`9012`). VirtualBox 값은 NucBox G3(Intel N100)의 VM `llmos-flutter-603`(아래)에서 시리얼 로그의 `first frame ... uptime=`과 `LLMOS ui memory`로 읽었다. 같은 VM에 다른 VM 하나가 같이 돌고 있었다. 처음 QEMU(linux-builder, KVM) debug 시제품의 첫 프레임은 uptime 5.61 s였다. release 엔진의 QEMU 값과 최대 프레임률은 재지 않았다.

렌더링: 800x600, 소프트웨어 렌더링 후 매 프레임 전체 화면 복사(1.9 MB). 화면이 바뀔 때만 그린다(debug 시제품의 대화 장면에서 `--stats`로 센 프레임은 5초에 약 10장).

### release AOT 엔진

Google은 임베더용 엔진을 debug로만 공개한다(`linux-x64/linux-x64-embedder.zip`. `linux-x64-release/`와 `linux-x64-profile/`의 `linux-x64-embedder.zip`은 404). GTK용 release zip(`linux-x64-release/linux-x64-flutter-gtk.zip`)에는 release `gen_snapshot`이 있지만, `libflutter_linux_gtk.so`는 Embedder API(`FlutterEngine*`)를 내보내지 않고 GTK·Pango·Cairo 등을 요구해서 쓸 수 없다. 그래서 엔진을 소스에서 빌드했다.

- `scripts/build-flutter-engine.sh`: depot_tools, `flutter/flutter` 모노레포 3.44.0 태그(엔진 커밋이 `4c525dac`인지 확인), `gclient sync`, `flutter/tools/gn --runtime-mode release --no-rbe --no-goma --no-enable-unittests --no-prebuilt-dart-sdk`, `ninja flutter/shell/platform/embedder:flutter_engine gen_snapshot`. 결과는 `build/flutter-engine/`(`libflutter_engine.so`, `gen_snapshot`, `ENGINE`, `SHA256SUMS`).
- linux-builder(12코어, `-j 8`)에서 `gclient sync` 4분(체크아웃 23 GB), ninja 엔진 3,786단계 약 10분, `gen_snapshot` 436단계 약 2분. 빌드는 `vpython3`와 `ninja`를 부르는데 depot_tools의 것은 자체 부트스트랩이 필요한 래퍼라서, 시스템 `python3`(그 이름으로)와 `ninja`를 쓴다. 처음 빌드는 같은 명령을 손으로 돌렸고, 그 뒤 스크립트를 같은 체크아웃으로 끝까지 돌려 같은 체크섬(`libflutter_engine.so` `d586e281…`, `gen_snapshot` `082805a1…`)을 얻었다. 빈 디렉터리에서 처음부터 스크립트로 돌린 적은 없다.
- 3.44.0 태그의 커밋은 `559ffa3f`이고, 그 커밋의 `bin/internal/engine.version`이 `4c525dac…`다(모노레포에서 엔진 해시는 이 파일 값). 스크립트는 이 값을 확인한다.
- `scripts/build-flutter-ui.sh`는 `build/flutter-engine/`이 있으면 release로 빌드한다. 앱은 Flutter SDK의 `frontend_server_aot`(`--aot --tfa`, `flutter_patched_sdk_product`)로 커널 파일을 만들고 위 `gen_snapshot --snapshot_kind=app-aot-elf`로 `app.so`를 만든다. `build/flutter-engine/`이 없으면 이전처럼 Google의 debug 엔진(체크섬 고정)과 JIT 번들이다(`FLUTTER_MODE=debug`로 강제).
- 엔진 바이너리는 저장소에 넣지 않았다. 재현은 위 스크립트로 한다. 같은 엔진을 여러 번 쓰려면 릴리스 자산으로 올리고 체크섬을 고정하는 것이 다음 단계다.

### Asterinas에서 고친 것

| 패치 | 증상 | 원인과 수정 |
|---|---|---|
| `9012-socket-fionread.patch` | 첫 HTTP 응답을 받은 뒤 화면이 더 이상 바뀌지 않았다. 키는 들어오는데(임베더가 센 키 수는 늘었다) 새 프레임이 없고, Dart 타이머도 돌지 않았다 | `/proc/<pid>/task/*/stat`로 보니 `io.flutter.ui` 스레드만 CPU를 100% 쓰고 있었다. `loglevel=info`(커널이 모든 syscall을 기록)로 다시 부팅하니 그 스레드가 `ioctl` + `read`를 끝없이 되풀이했다. Asterinas는 `FIONREAD`를 pipe·tty·inotify에만 구현하고 소켓에는 `ENOTTY`를 돌려준다. Dart VM은 소켓을 읽기 전에 `FIONREAD`로 남은 바이트를 묻기 때문에 읽기 이벤트 루프가 끝나지 않았고, 마이크로태스크가 이벤트 루프를 굶겨 프레임과 타이머가 멈췄다. Unix 스트림 소켓(수신 링버퍼 길이)과 TCP 소켓(`recv_queue`)에 `FIONREAD`를 구현했다 |
| `9011-framebuffer-mirror-pause-in-graphics-mode.patch` | 앱 위에 커널 로그와 `LLMOS ...` 줄이 덧그려졌다 | 우리 `9006` 미러는 VT 모드를 모른다. VT가 그래픽 모드가 되면 미러도 멈추고, 텍스트 모드로 돌아오면 다시 그린다 |

timerfd·eventfd·epoll의 스레드 간 깨우기, Flutter 엔진(fml)이 timerfd를 거는 방식(`TFD_TIMER_ABSTIME`, `it_interval = it_value`, 쉴 때 `TimePoint::Max`)도 의심해서 게스트 안에서 정적 프로그램으로 확인했다. 모두 리눅스와 같게 동작했다.

## VirtualBox 기준 구성에서 확인

| 부팅(첫 프레임 전) | 첫 화면 | 영어로 대화 | 한국어로 대화 |
|---|---|---|---|
| ![부팅 로고와 로그](images/flutter-ui-vbox-0-boot.png) | ![첫 화면](images/flutter-ui-vbox-1-home.png) | ![영어](images/flutter-ui-vbox-2-english.png) | ![한국어](images/flutter-ui-vbox-3-korean.png) |

<sub>VirtualBox 7.2 창을 호스트 화면에서 캡처(2026-12-19, GMKtec NucBox G3, Intel N100). 기본 부팅: 커널 명령줄에 `llmos.ui`가 없다. release AOT 엔진. 키 입력은 `VBoxManage controlvm keyboardputstring`/`keyboardputscancode`(i8042 PS/2 경로), 한글은 Shift+Space로 바꾼 뒤 2벌식 자판 글자(`gksrnrdml tnehsms djeldlsrkdy?`)를 넣었다. 첫 장은 Flutter 첫 프레임 전의 텍스트 콘솔(로고와 `[init]` 줄), 이어서 같은 부팅의 Flutter 화면이다.</sub>

- **VM**: `llmos-flutter-603`(새로 만듦, 설명에 "safe to delete"). 주인이 정한 기준 VM `llmos-nucboxg3-qwen05b-vbox-v020`과 같은 설정(3072 MB, 2 vCPU, ICH9, BIOS, `Boot SATA`의 광 디스크 부팅, `Model NVMe` 데이터 디스크, NAT `127.0.0.1:18190`→8080)을 `VBoxManage`로 따로 만들었다. 기준 VM은 그동안 실행 중이었고 건드리지 않았다(읽기만 함). 데이터 디스크는 꺼져 있던 `virtualbox-nucboxg3-qwen05b-v2`의 `model.vdi`를 `clonemedium`으로 복제했다(Qwen2.5-0.5B Q4_K_M).
- **ISO**: `scripts/run-virtualbox.ps1`과 같은 BIOS GRUB ISO(`grub-mkrescue`, `gfxpayload=800x600x32`). 커널 명령줄은 `console=ttyS0 earlycon loglevel=error ip=dhcp uniapp.mode=app uniapp.data=auto spare_cpu=last llmos.threads=1`. 2 vCPU 중 하나는 `spare_cpu=last`로 비워 두므로 추론 스레드는 1이다(`run-virtualbox.ps1 -Threads 1`과 같다).
- **확인한 것**: 첫 프레임까지 로고와 부팅 로그가 보인다. Flutter 첫 화면에서 Enter(내장 모델) → `POST /v1/llmos/setup`이 저장됐다(호스트에서 `GET /v1/llmos/setup`: `"configured_by":"saved"`, `"current":{"backend":"builtin"}`). 영어 질문에 영어로, 한국어 질문에 한국어로 답했다. 호스트에서 admin token 없이 보낸 `POST /v1/llmos/setup`은 403이었다.
- **세 번 돌렸다**: debug 엔진 + `llmos.ui=flutter`(첫 프레임 8.90 s), setup API를 넣고 rebase한 뒤 같은 조건(8.56 s), release 엔진 + 기본 부팅(4.38 s, 4.86 s). 위 그림은 마지막 실행이다.
- **캡처 방법**: VM은 GUI로 띄우고 창 위치를 VM 자체 설정(`GUI/LastNormalWindowPosition`)으로 다른 VM 창과 겹치지 않게 잡았다. 화면 캡처는 그 창 영역만 복사했다. VirtualBox의 "마우스 통합"·"키보드 잡기" 알림이 화면을 가려서, 실행하는 동안만 전역 `GUI/SuppressMessages`에 두 항목을 더했다가 끝나고 원래 값(`confirmInputCapture`)으로 되돌렸다.

## 직접 해 보기

x86-64 리눅스 호스트(Docker buildx), [README](../README.md)의 빌드가 되는 환경:

```sh
scripts/build-flutter-engine.sh              # (선택) release 엔진, 처음 한 번 약 15분·30 GB
scripts/build-flutter-ui.sh                  # build/flutter-ui/opt/flutter (release 엔진이 있으면 AOT)
scripts/build.sh initramfs                   # UI=flutter가 기본: rootfs에 /opt/flutter
scripts/build.sh kernel-asterinas            # 9011, 9012 포함
scripts/mkusb.sh                             # GRUB 이미지
QEMU_EXTRA="-monitor unix:$PWD/build/usb/mon.sock,server,nowait" scripts/run-usb.sh
```

QEMU 창(또는 모니터의 `screendump`, `sendkey`)에서 화면을 보고 입력한다. VirtualBox는 `scripts/run-virtualbox.ps1 -Threads 1`(BIOS GRUB ISO). `llmos.ui_stats=1`을 더하면 임베더가 5초마다 프레임·키 수를 로그로 남긴다. 앱만 빌드 호스트에서 확인하려면 `flutter_fb --headless --snapshot /tmp/ui.ppm --exit-after-ms 6000 --aot app.so ...`.

`llmos.ui=console`로 부팅하면 `LlmOs.Display`는 시작하지 않고 화면 전용 소켓도 열지 않는다. 화면은 텍스트 콘솔이고 웹 채팅은 그대로다. `UI=none`으로 빌드한 이미지는 `/opt/flutter`가 없어서 언제나 콘솔이다.

## 남은 일

1. **release 엔진 배포.** 지금은 `scripts/build-flutter-engine.sh`로 각자 빌드한다. 한 번 빌드한 `libflutter_engine.so`와 `gen_snapshot`을 릴리스 자산으로 올리고 Dockerfile에서 체크섬으로 받으면 빌드 호스트마다 30 GB·15분이 필요 없다. 엔진 `strip` 뒤 17.6 MB 중 쓰지 않는 부분(Impeller, Vulkan 경로)을 GN 인자로 더 뺄 수 있는지도 볼 일이다.
2. **게이트웨이 설정을 Flutter 화면에서.** 지금 Flutter 첫 화면은 내장/게이트웨이 선택만 하고, 게이트웨이 주소·키·모델 입력은 콘솔의 `/setup`에 맡긴다. `POST /v1/llmos/setup`은 이미 그 필드를 받지만 admin token이 있어야 하므로([setup-approval](setup-approval.ko.md)) 화면에 토큰 입력도 필요하다.
3. **콘솔과 화면의 첫 화면 동기화.** 저장 안 된 첫 부팅에서는 시리얼의 콘솔 첫 화면과 Flutter 첫 화면이 둘 다 뜬다. Flutter에서 고르면 저장은 되지만 시리얼의 콘솔은 자기 질문을 계속 기다린다.
4. **DRM으로 옮기기(A').** 커널이 부트 프레임버퍼를 DRM으로 넘기면 fb0이 사라질 수 있다. present 콜백을 dumb buffer + `DIRTYFB`로 바꾸면 된다.
5. **입력.** 마우스(i8042 mouse가 evdev로 보임), 키 반복 속도, US 외 배열. 지금은 키보드 전용 UI다. N100 실물은 USB 입력 드라이버가 없어 아직 쓸 수 없다([n100-baremetal.md](n100-baremetal.md)).
6. **0.0.0.0 바인드.** 커널이 `0.0.0.0`을 모든 인터페이스에 열면 `127.0.0.1:8080`도 쓸 수 있다. 지금은 Unix 소켓이 더 단순하고 NIC 유무와 무관해서 그대로 둔다.
7. **riscv64.** Flutter 엔진이 x86-64용만 들어 있다. riscv64 이미지(게이트웨이 전용)는 콘솔 화면이다.
