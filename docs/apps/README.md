# llm-os 위에서 도는 앱 만들기 (앱 계약 v1)

llm-os는 이 저장소 밖에서 만든 앱을 패키지로 받아 실행한다. 앱은 llm-os의 일부가 아니다. 앱의 코드는 앱의 저장소에 있고, 빌드한 패키지만 데이터 디스크(또는 이미지)에 얹는다. 이 문서는 앱을 만드는 사람을 위한 계약이다: 패키지 모양, llm-os가 앱에 주는 것, 앱이 지켜야 할 것, 막혀 있는 것과 막혀 있지 않은 것.

- 구현: `app/lib/llmos/apps.ex`(찾기·시작), `app/lib/llmos/apps/manifest.ex`(매니페스트), `app/lib/llmos/apps/mount.ex`(`/apps/<id>/`), `app/lib/llmos/display.ex`(화면 전환), `ui/flutter/lib/main.dart`(홈 화면의 앱 목록)
- 예제: [`examples/apps/hello`](../../examples/apps/hello)(OTP 앱 + Flutter 화면, 질문하면 답과 후속 질문 세 개를 보여 준다)
- 사용 사례: [followups-agent](followups-agent.md)(비공개 앱이 이 계약으로 llm-os 위에서 도는 경우)
- 라이선스 경계: [THIRD_PARTY_LICENSES.md](../../THIRD_PARTY_LICENSES.md#llm-os-위에서-도는-앱)

```mermaid
flowchart LR
    subgraph PKG["앱 패키지 (/data/apps/&lt;id&gt; 또는 /opt/apps/&lt;id&gt;)"]
      MF["llmos-app.json"]
      OTP["lib/*/ebin (kind otp)"]
      EXE["bin/... (kind exec)"]
      SCR["screen/app.so + flutter_assets"]
    end

    subgraph BEAM["beam.smp"]
      APPS["LlmOs.Apps<br/>찾기 · 시작 · 재시작"]
      ROUTER["LlmOs.Router<br/>/v1/... (OpenAI 호환)<br/>/apps/&lt;id&gt;/..."]
      LOADED["앱의 OTP 애플리케이션<br/>(같은 VM, temporary)"]
      DISP["LlmOs.Display"]
    end

    PROC["exec 앱 프로세스<br/>LLMOS_APP_SOCKET에서 HTTP"]
    FL["flutter_fb<br/>홈 화면 ⇄ 앱 화면"]

    MF --> APPS
    OTP --> APPS --> LOADED
    EXE --> APPS --> PROC
    SCR --> DISP --> FL
    LOADED -- "/apps/&lt;id&gt;/ (Plug)" --- ROUTER
    PROC -- "/apps/&lt;id&gt;/ (Unix 소켓 프록시)" --- ROUTER
    LOADED -- "HTTP: /tmp/llmos.sock, 127.0.0.1:8081" --> ROUTER
    PROC -- "HTTP" --> ROUTER
    FL -- "HTTP: /tmp/llmos.sock" --> ROUTER
```

## 1. 패키지

앱 하나는 디렉터리 하나다. 디렉터리 이름이 앱 id다.

```text
<id>/
  llmos-app.json                       매니페스트 (필수)
  lib/<이름>-<버전>/ebin/*.beam, *.app  kind otp: 앱과, llm-os에 없는 의존 라이브러리
  lib/<이름>-<버전>/priv/...
  bin/...                              kind exec: 실행 파일
  screen/app.so                        화면 (선택): llm-os 엔진용 AOT 코드
  screen/flutter_assets/               화면의 에셋 (폰트 포함)
```

llm-os는 다음 두 곳에서 앱을 찾는다. 같은 id가 둘 다 있으면 이미지 쪽이 이긴다.

| 위치 | 어떻게 넣나 |
|---|---|
| `/opt/apps/<id>` | 이미지에 넣는다: `APPS=build/apps scripts/build.sh initramfs` |
| `<data>/apps/<id>` | 데이터 볼륨(`/data`)에 넣는다: `APPS=build/apps scripts/mkmodel-volume.sh build/models build/model.raw` |

커널 명령줄 `llmos.apps=off`는 앱을 하나도 띄우지 않고, `llmos.apps=hello,other`는 적은 id만 띄운다. 기본은 찾은 앱 전부다.

### 매니페스트 `llmos-app.json`

```json
{
  "llmos_app": 1,
  "id": "hello",
  "name": "Hello (example app)",
  "version": "0.1.0",
  "kind": "otp",
  "otp": {"app": "hello", "plug": "Hello.Router"},
  "screen": {"aot": "screen/app.so", "assets": "screen/flutter_assets"},
  "expose": false,
  "license": "Apache-2.0"
}
```

| 필드 | 필수 | 뜻 |
|---|---|---|
| `llmos_app` | 예 | 계약 버전. 지금은 `1`. 다른 값이면 앱을 띄우지 않는다 |
| `id` | 예 | `^[a-z][a-z0-9_]{0,31}$`, 디렉터리 이름과 같아야 한다. URL(`/apps/<id>/`)과 소켓 이름에 쓰인다 |
| `name`, `version` | 아니오 | 홈 화면과 `GET /v1/llmos/apps`에 보이는 이름과 버전 |
| `kind` | 예 | `otp`, `exec`, `screen` 중 하나 (아래 2장) |
| `otp.app` | otp면 예 | 시작할 OTP 애플리케이션 이름 (`.app` 파일 이름) |
| `otp.plug` | 아니오 | `/apps/<id>/`에 답할 Plug 모듈 (예: `Hello.Router`) |
| `exec.path` | exec면 예 | 실행 파일 (패키지 안의 상대 경로) |
| `exec.args` | 아니오 | 인자 목록 |
| `exec.loader` | 아니오 | 동적 링크 실행 파일이면 함께 넣은 로더 (예: `lib/ld-linux-x86-64.so.2`). 로더 옆 디렉터리가 라이브러리 경로가 된다 |
| `screen.assets` | 화면이 있으면 예 | `flutter build bundle`의 `flutter_assets` |
| `screen.aot` | 아니오 | release 엔진용 `app.so`. 없으면 debug 엔진 이미지에서만 돈다 |
| `expose` | 아니오 | `true`면 `/apps/<id>/`를 네트워크 포트(`:8080`)에도 연다. 기본 `false` |
| `permissions` | 아니오 | 앱이 쓰려는 장치: `audio.input`(마이크), `audio.output`(스피커). 적는 것은 요청이고 사람이 한 번 허락해야 쓴다([device-connections](../device-connections.ko.md)). `unconfined`는 가두지 않고 돌겠다는 요청이다(4장). `otp` 앱과 화면이 있는 앱은 적지 않아도 요청한 것으로 본다. `network`(네트워크)는 초안이고 아직 무시한다([security-layers](../security-layers.ko.md)) |
| `license` | 아니오 | 앱의 라이선스 (SPDX). `GET /v1/llmos/apps`에 보인다 |

경로는 모두 패키지 안의 상대 경로여야 한다(`..`나 절대 경로는 거부).

이 표의 기계용 원본은 JSON Schema [`app/priv/schemas/llmos-app.v1.schema.json`](../../app/priv/schemas/llmos-app.v1.schema.json)이다. `LlmOs.Apps.Manifest`가 모든 매니페스트를 이 스키마로 검사하고, 틀린 필드를 모두 이유와 함께 적어 앱을 띄우지 않는다(예: `exec.args[1] must be a string; otp is missing`). 스키마로 적을 수 없는 세 규칙(id가 디렉터리 이름과 같을 것, id가 기계의 홈 화면 몫인 `home`이 아닐 것, 경로가 패키지 밖으로 나가지 않을 것)만 Elixir 코드에 있다. 표에 없는 필드는 허용되고 무시된다. 앱을 빌드할 때 같은 스키마로 미리 검사할 수 있다. 스키마 키워드는 [docs/schemas.md](../schemas.md)의 부분집합만 쓴다.

## 2. 앱의 종류

### `otp`: llm-os의 BEAM 안에서 도는 OTP 앱 (1순위)

Elixir/Erlang 앱을 llm-os와 같은 VM에서 돌린다. 프로세스 하나, 런타임 하나라서 가장 가볍다(메모리는 앱이 만드는 프로세스와 데이터만큼).

- `LlmOs.Apps`가 `lib/*/ebin`을 코드 경로에 더하고 모듈을 모두 읽은 뒤 `Application.ensure_all_started(app, :temporary)`로 시작한다. temporary라서 앱이 죽어도 llm-os는 살아 있다.
- **llm-os가 이미 가진 라이브러리는 llm-os의 것이 쓰인다.** 패키지에 같은 이름의 라이브러리(예: `plug`)가 있어도 건너뛴다. 한 VM에 같은 라이브러리는 하나만 있을 수 있기 때문이다. 지금 llm-os가 가진 것: Erlang/OTP 29.1.1의 표준 애플리케이션(kernel, stdlib, crypto, ssl, public_key, inets, logger 등), Elixir 1.20.4, 그리고 `app/mix.lock`의 `bandit`, `plug`, `mint`, `thousand_island`, `hpax`, `mime`, `plug_crypto`, `telemetry`, `websock`. 이 버전에 맞춰 빌드한다(`scripts/build-app.sh`가 그렇게 한다).
- **llm-os에 이미 있는 모듈 이름을 정의하는 앱은 띄우지 않는다**(`app_failed ... already exists in llm-os`). 모듈 이름은 앱 이름으로 시작하게 짓는다.
- **NIF는 쓸 수 없다.** 이미지에 `dlopen`이 없다(NIF는 `beam.smp`에 정적으로 링크하는 것만 된다). 순수 Elixir/Erlang 라이브러리만 넣는다.
- 컴파일은 이미지와 같은 Elixir/OTP로 한다. 더 새 버전으로 만든 `.beam`은 읽히지 않는다.
- 설정은 애플리케이션 환경 `Application.get_env(<app>, :llmos)`로 받는다(아래 3.1의 맵).
- `otp.plug`가 있으면 `/apps/<id>/...` 요청이 그 Plug로 간다. `conn.script_name`은 `["apps", "<id>"]`, `conn.path_info`는 그 뒤다.

### `exec`: 따로 도는 실행 파일

Go, Rust 같은 다른 언어의 앱은 실행 파일 하나로 낸다.

- **정적 링크한 x86-64 리눅스 ELF**가 기본이다(이미지에는 `/lib`도 동적 로더도 없다). 동적 링크가 필요하면 Flutter 화면처럼 로더와 라이브러리를 패키지에 같이 넣고 `exec.loader`를 적는다.
- **커널이 가둔다**([4장](#4-권한-경계)). 자기 패키지(`/app`, 읽기 전용), 자기 데이터(`/data`), 빈 `/tmp`(메모리), API 소켓만 보이고 네트워크는 없다. 지금은 linux-min 커널에서만 된다. 가둘 수 없는 커널에서는 기계 앞의 사람이 허락해야 뜬다.
- llm-os가 OS 프로세스로 띄우고(작업 디렉터리 `LLMOS_APP_DATA`), 출력은 시리얼 콘솔에 `LLMOS app <id> | ...`로 나온다. 끝나면 3초 뒤 다시 띄우고, 연달아 5번 끝나면 멈춘다(`state: failed`).
- **stdin이 닫히면 끝나야 한다.** 가둔 앱은 2초를 기다린 뒤 자식까지 모두 끝낸다. 가두지 않은 앱을 멈추는 방법은 이것뿐이다.
- `/apps/<id>/`에 답하려면 `LLMOS_APP_SOCKET`(Unix 소켓 경로)에서 HTTP/1.1로 듣는다. llm-os가 요청을 넘기고([3.5](#35-요청-헤더)의 헤더는 뺀다) 답을 오는 대로 돌려준다(SSE 가능, WebSocket은 안 된다). 요청 본문은 8 MB까지.
- Asterinas에서 실행 파일이 쓰는 시스템 호출이 다 되는지는 앱마다 확인해야 한다. Go 런타임(시그널 선점, `epoll`, `clone`)은 Asterinas에서 아직 확인하지 않았다.

### `screen`: 화면만 있는 앱, 그리고 모든 앱의 화면

`screen`이 있는 앱은 홈 화면의 "앱" 목록에 나온다. 고르면 `LlmOs.Display`가 홈 화면 프로세스에 끝내라고 하고(`flutter_fb` stdin의 `q:`) 같은 엔진으로 앱의 화면을 띄운다. 앱 화면이 끝나면 홈 화면이 다시 뜬다.

- **엔진과 같은 Flutter로 빌드해야 한다**: Flutter 3.44.0(엔진 `4c525dac`). AOT `app.so`는 그 엔진의 `gen_snapshot`으로 만든 것만 읽힌다. `scripts/build-app.sh`가 `builder/app-screen.Dockerfile`로 홈 화면과 같은 방법으로 만든다.
- 화면은 800x600(GRUB이 요청한 프레임버퍼), 소프트웨어 렌더러다. GPU, 플랫폼 뷰, WebView, 텍스처 없음. `uses-material-design: false`를 권한다(아이콘 폰트를 쓰려면 직접 넣는다).
- **폰트는 앱이 가져온다.** 엔진에 fontconfig도 시스템 폰트도 없다. 한글을 쓰려면 한글 폰트를 에셋에 넣는다(예제는 홈 화면과 같은 나눔고딕, SIL OFL 1.1).
- **키 입력은 플랫폼 채널 `llmos/key`(StringCodec)로 온다**: `c:<글자>`(시프트 적용된 글자), `k:<이름>`(`Enter`, `Backspace`, `Delete`, `Left`, `Right`, `Up`, `Down`, `Home`, `End`, `Escape`, `Tab`, `PageUp`, `PageDown`, `HanEng`). US 배열이고 입력기가 없다. 한글 조합이 필요하면 앱이 한다(홈 화면의 `ui/flutter/lib/hangul.dart` 참고). 마우스·터치는 아직 없다.
- **돌아가는 길을 앱이 만든다**: 프로세스를 끝내면(`exit(0)`) 홈 화면이 다시 뜬다. 화면 전환 API는 홈 화면만 쓸 수 있다. 예제는 Esc에 붙였다.
- 화면은 llm-os API에 Unix 소켓 `/tmp/llmos.sock`으로 닿는다(홈 화면과 같다). 자기 서버 쪽은 `/apps/<id>/...`다.

## 3. llm-os가 앱에 주는 것

### 3.1 설정

`exec` 앱은 환경 변수로, `otp` 앱은 `Application.get_env(<app>, :llmos)`의 맵(키는 같은 문자열)으로 받는다.

| 이름 | 예 | 뜻 |
|---|---|---|
| `LLMOS_APP_ID` | `hello` | 앱 id |
| `LLMOS_APP_DIR` | `/data/apps/hello` | 패키지 디렉터리. 읽기 전용으로 다룬다 |
| `LLMOS_APP_DATA` | `/data/app-data/hello` | 앱이 쓸 수 있는 디렉터리(시작할 때 만든다). 데이터 볼륨이 없으면 `/tmp/app-data/<id>`(부팅마다 사라짐) |
| `LLMOS_APP_SOCKET` | `/tmp/apps/hello.sock` | exec 앱이 `/apps/<id>/` 요청을 받을 Unix 소켓 |
| `LLMOS_API_SOCKET` | `/tmp/llmos.sock` | llm-os API (HTTP over Unix 소켓) |
| `LLMOS_API_URL` | `http://127.0.0.1:8081` | 같은 API, TCP. Unix 소켓을 못 쓰는 클라이언트용 |
| `OPENAI_BASE_URL` | `http://127.0.0.1:8081/v1` | OpenAI SDK가 읽는 이름 그대로 |
| `LLMOS_APP_TOKEN` | `llmosapp_…` | 이 앱이 누구인지 알리는 토큰. **`/healthz` 말고 모든 요청에 `Authorization: Bearer`로 넣는다.** 앱마다 다르고 시작할 때마다 새로 만든다. 파일이나 로그에 적지 않는다. 앱의 화면은 환경 변수 `LLMOS_APP_TOKEN`으로 자기 것을 받는다 |
| `OPENAI_API_KEY` | `llmosapp_…` | 위와 같은 토큰. OpenAI SDK는 이것을 Bearer로 보내므로 고치지 않아도 된다 |

`exec` 앱의 환경은 이 표의 이름과 `LLMOS_APP_DIR`에 `HOME`(= `LLMOS_APP_DATA`)을 더한 것이 전부다. `PATH`, `LANG`, `TERM`이나 llm-os 자신의 변수(`KERNEL_CMDLINE` 등)는 없다. 앱의 Flutter 화면은 `HOME`과 `LLMOS_APP_TOKEN`만 받는다.

**가둔 `exec` 앱**이 받는 값은 이렇다. 경로를 코드에 적지 말고 변수를 읽으면 가두든 아니든 같은 앱이 돈다.

| 이름 | 가둔 앱의 값 |
|---|---|
| `LLMOS_APP_DIR` | `/app` |
| `LLMOS_APP_DATA`, `HOME` | `/data` |
| `LLMOS_APP_SOCKET` | `/run/app/app.sock` |
| `LLMOS_API_SOCKET` | `/run/llmos/api.sock` |
| `LLMOS_API_URL`, `OPENAI_BASE_URL` | **없다.** 네트워크가 없어 `127.0.0.1`에도 닿지 않는다. API는 Unix 소켓으로 부른다 |

`127.0.0.1:8081`(`llmos.app_port`로 바꿈)은 앱이 있을 때만 열리는 루프백 리스너다. 네트워크 포트 `:8080`과 달리 이미지 안에서만 닿고, 가둔 앱은 닿지 못한다.

### 3.2 HTTP API (OpenAI 호환 + `/v1/llmos/*`)

앱이 쓰는 것은 홈 화면과 외부 클라이언트가 쓰는 API와 같다(`app/lib/llmos/router.ex`). 계약 v1에 드는 것:

| 요청 | 뜻 |
|---|---|
| `POST /v1/chat/completions` | OpenAI Chat Completions. `stream: true`면 SSE. `model`은 생략해도 된다: 내장 모델이면 그 모델, 게이트웨이면 `llmos.upstream_model`(없으면 400이므로 `GET /v1/models`의 id를 넣는 것이 안전하다). 답은 사용자의 언어를 따른다(`x-llmos-lang` 응답 헤더). `tools`에 llm-os 내장 도구 이름을 적거나 클라이언트 도구를 넣을 수 있다 |
| `GET /v1/models` | 지금 답하는 모델 |
| `GET /v1/llmos/status` | 엔진 상태(`loading`/`ready`/`error`), 메모리, 마지막 생성 속도 |
| `GET /v1/llmos/tools` | 내장 도구 목록 |
| `GET /v1/llmos/apps` | 앱 목록과 상태(`running`/`failed`/`restarting`), 화면 유무, 마운트 경로, 떠 있는 앱을 무엇이 가두는지(`isolation`), exec 앱 프로세스의 `rss_kb`(OTP 앱은 `null`: beam.smp를 같이 쓴다) |
| `/apps/<id>/...` | 그 앱의 서버 쪽 |

답을 만드는 쪽이 이 기계의 모델(llama.cpp)이든 게이트웨이(다른 기계의 OpenAI 호환 서버)든 앱은 같은 API를 쓴다. 그래서 OpenRouter 같은 외부 API를 부르던 앱은 base URL과 모델 이름만 바꾸면 된다.

**앱에는 막혀 있는 것:** `POST /v1/llmos/setup`(백엔드 선택), `POST /v1/llmos/approvals/:id`(도구 변경의 승인과 거절), `POST /v1/llmos/tasks`(작업 제출과 판정), 다른 앱의 장치 허락, 화면 전환. 사람이 고르고 승인하는 것이다. 앱 토큰만으로는 403이고, 관리 토큰을 함께 보내면 네트워크에서와 같이 된다(화면 전환과 `hand_in`은 관리 토큰으로도 안 된다). 앱이 할 수 있는 것은 대화, 읽기(모든 GET), 자기 장치 쓰기와 멈춤, **자기** 허락 거두기, 자기 `/apps/<id>/`와 `expose`된 다른 앱의 경로다([security-layers 3.3절](../security-layers.ko.md#33-신원과-로컬-api)).

### 3.3 화면·입력

2장의 `screen` 참고. 한 번에 하나의 화면(홈 또는 앱 하나)이 프레임버퍼 전체를 쓴다.

### 3.4 음성·화면 공유

**마이크와 스피커의 API는 있고, 기본 이미지에는 소리 드라이버가 없다.** 그래서 지금은 목록이 비어 있다. 음성 왕복 실험([gates/exp1-voice-roundtrip.md](../gates/exp1-voice-roundtrip.md))은 음성 인식·합성을 이미지 밖에서 돌렸다.

앱이 스피커로 말하는 순서는 이렇다. 규칙과 이유는 [device-connections](../device-connections.ko.md), 경로의 원본은 [OpenAPI](../../specs/openapi/llmos.v1.yaml)다.

1. 매니페스트에 `"permissions": ["audio.output"]`을 적는다.
2. 관리자가 한 번 허락한다: `POST /v1/llmos/devices/grants {"app": "…", "permission": "audio.output", "granted": true}`와 `x-llmos-admin-token`. 홈 화면에서 묻는 것은 다음 단계다.
3. `GET /v1/llmos/devices`에서 `kind`가 `audio.output`인 장치의 `id`를 고른다. id를 저장해 두지 않는다.
4. `POST /v1/llmos/devices/{id}/stream`에 `Authorization: Bearer $LLMOS_APP_TOKEN`, `content-type: audio/L16;rate=24000;channels=1`로 소리를 만드는 대로 보낸다(big-endian). 답의 `played_ms`가 실제로 들린 길이다.

[`examples/apps/sound`](../../examples/apps/sound)가 이 순서대로 신호음을 내고, 마이크로 들은 소리의 크기와 높이만 잰다. 소리 드라이버가 든 시험 이미지에서 돈다([device-connections 12절](../device-connections.ko.md#12-2단계-구현-2026-12-28)).

마이크는 같은 경로의 `GET`이다. **화면의 사용 중 표시가 생기기 전에는 403 `indicator_unavailable`로 거절된다.** 카메라와 화면 공유는 없다.

### 3.5 요청 헤더

`/apps/<id>/...` 요청의 헤더 가운데 llm-os에 자신을 증명하려고 보낸 것은 앱에 넘기지 않는다. `otp` 앱의 Plug(WebSocket 업그레이드 포함)와 `exec` 앱이 같다. 이름의 대소문자는 가리지 않고, 같은 헤더가 여러 번 와도 하나씩 모두 본다.

| 헤더 | 앱에 가나 |
|---|---|
| `x-llmos-admin-token` | 가지 않는다 |
| `Authorization`, API 키가 있는 기계의 네트워크 포트 | 가지 않는다. 이 자리는 기계의 키가 쓴다 |
| `Authorization`, 로컬(소켓·루프백) 또는 API 키가 없는 기계 | 간다. 다만 값에 기계의 API 키가 들어 있으면 그 헤더는 가지 않는다 |
| `Cookie` | 간다. llm-os는 쿠키를 쓰지 않으므로 모두 앱의 것이다 |

API 키가 있는 기계의 네트워크에서도 앱이 자기 사용자를 확인해야 하면 `Authorization` 대신 쿠키나 앱만의 헤더(예: `x-<id>-token`)를 쓴다. 앱이 llm-os API를 부를 때는 로컬 주소(3.1)를 쓰면 되고, 받은 요청의 키는 필요 없다.

## 4. 권한 경계

`exec` 앱은 커널이 가둔다. 가둘 수 없는 앱은 **기계를 맡긴 것과 같으므로**, 데이터 디스크에서 온 것이면 기계 앞의 사람이 앱마다 한 번 허락해야 뜬다. 앱이 지금 어느 쪽인지는 `GET /v1/llmos/apps`의 `isolation.level`과 콘솔의 `/apps`에 나온다.

| 앱 | linux-min | Asterinas, riscv64 이미지 |
|---|---|---|
| `exec` | 가둔다(`isolated`) | 허락해야 뜬다(`none`) |
| `exec` + `permissions: ["unconfined"]` | 허락해야 뜬다(`none`) | 허락해야 뜬다(`none`) |
| `otp`, `screen`, 화면이 있는 `exec` | 허락해야 뜬다(`none`) | 허락해야 뜬다(`none`) |
| 이미지(`/opt/apps`)에 넣은 앱 | 묻지 않는다. `exec`는 가둘 수 있으면 가둔다 | 묻지 않는다(`none`) |

### 허락하고 거두기

허락은 콘솔(직렬 포함)이나 홈 화면에서만 한다. HTTP로는 관리 토큰이 있어도 `403 console_only`다. 화면도 콘솔도 없는 기계는 앱을 이미지에 넣는다.

- **콘솔:** `/apps`로 앱과 이유를 보고, `/allow <id>`를 입력한 뒤 `y`. 거둘 때는 `/disallow <id>`.
- **홈 화면:** 기다리는 앱이 앱 목록에 "허락이 필요합니다"로 나온다. 고르고 `Y`를 누른다.
- 허락은 데이터 디스크에 남아 다시 켜도 그대로고, 감사 로그에 `device_grant`로 남는다. 데이터 디스크에 쓸 수 없으면 허락되지 않는다.
- 거두면 앱에 멈추라고 하고 다시 띄우지 않는다. 가두지 않은 앱이라 **확실히 끝내려면 다시 켜야 한다.**
- 허락은 앱 id에 붙는다. 패키지를 같은 id의 다른 것으로 바꿔도 허락이 남는다. 바꾸기 전에 거둔다.

### 전에 쓰던 앱을 옮기기

이 판부터 데이터 디스크의 앱은 다음 가운데 하나를 해야 돈다.

1. **`otp` 앱, 화면이 있는 앱:** 부팅한 뒤 위처럼 한 번 허락한다.
2. **`exec` 앱을 linux-min에서:** 그대로 가둬진다. TCP(`LLMOS_API_URL`, `OPENAI_BASE_URL`)로 API를 부르던 앱은 `LLMOS_API_SOCKET`을 쓰게 고친다. 인터넷이 필요하거나 데이터 디렉터리의 파일을 실행하는 앱은 아직 가둘 수 없다. 매니페스트에 `"permissions": ["unconfined"]`를 적고 허락한다.
3. **`exec` 앱을 Asterinas에서:** 한 번 허락한다.
4. 또는 이미지를 직접 만들 때 `APPS=`로 앱을 넣는다. 묻지 않는다.

앱의 데이터(`/data/app-data/<id>`)는 가둔 앱을 처음 띄울 때 그 앱 전용 사용자의 것으로 바뀐다. 하드 링크가 여럿인 파일은 바꾸지 않는다.

### 무엇이 막혀 있고 무엇이 아닌지

| 경계 | 상태 |
|---|---|
| 네트워크에서 앱 쪽 경로 | `/apps/<id>/`는 기본적으로 로컬에서만 보인다(네트워크에서는 404). `expose: true`인 앱만 `:8080`에 열리고, 그때도 `llmos.api_key`가 있으면 Bearer가 필요하다(`/v1`과 같다) |
| 화면 전환 | `/v1/llmos/apps/<id>/open`, `/v1/llmos/screen/home`은 홈 화면만(네트워크와 앱은 403) |
| 매니페스트 경로 | 패키지 밖을 가리키면 앱을 띄우지 않는다 |
| 모듈 이름 | llm-os에 이미 있는 모듈을 다시 정의하는 OTP 앱은 띄우지 않는다 |
| 앱이 죽을 때 | OTP 앱은 temporary라 VM이 살아 있다. exec 앱은 다시 띄우고, 5번 연달아 죽으면 멈춘다 |
| **OTP 앱의 격리** | **없다.** 같은 VM이라 어떤 모듈이든 부를 수 있고 llm-os의 상태와 파일(`/data/llmos/upstream_api_key` 포함)에 닿는다 |
| **가둔 `exec` 앱** | 남의 파일과 데이터, `/data/llmos`, 다른 프로세스, 장치, 네트워크(루프백 포함), 마운트가 막힌다. 앱마다 전용 사용자다. 시작할 때마다 막히는지 해 보고, 하나라도 되면 띄우지 않는다. 시험 목록: [`scripts/confine-test.py`](../../scripts/confine-test.py) |
| 가둔 앱의 사용량 | 앱 전체에 기계 메모리의 1/4(적어도 128 MB)과 프로세스 512개, 앱 하나에 그 절반과 128개. 넘으면 그 앱만 끝나거나 거절된다. `/tmp`도 이 메모리에 든다. CPU는 llm-os보다 뒤에 받는다. **데이터 디스크 용량에는 한도가 없다** |
| 가두지 않은 `exec` 앱 | **프로세스 경계뿐이다.** root로 돌고 모든 것에 닿는다. llm-os의 환경 변수는 받지 않는다(3.1) |
| **로컬 API의 권한** | 토큰으로 홈 화면과 앱을 구별하고, 앱은 3.2의 것만 할 수 있다. 토큰이 없으면 401이다. 가두지 않은 앱이 남의 토큰을 훔치는 것까지 막지는 못한다 |
| 마이크·스피커 | 허락받은 앱만 API로 쓴다. 토큰으로 앱을 가리므로 다른 앱의 이름으로 요청할 수 없다. 가두지 않은 앱에는 **실수를 막을 뿐이다** |
| 데이터 볼륨 | 데이터 볼륨에 쓸 수 있는 사람은 앱을 넣을 수 있다. 앱을 끄려면 `llmos.apps=off` |

그래서 가두지 않은 앱은 **믿는 것만 넣는다.** 커널 자체의 취약점은 어느 쪽도 막지 못한다.

## 5. 빌드와 설치

```sh
# 1) 패키지 만들기: 앱 저장소의 체크아웃을 가리킨다. 이 저장소에 복사하지 않는다.
scripts/build-app.sh /path/to/app-checkout build/apps        # -> build/apps/<id>/

# 2a) 데이터 볼륨에 넣기 (모델과 같은 볼륨). 가둘 수 없는 앱은 부팅한 뒤 /allow <id>로 한 번 허락한다(4장)
APPS=build/apps scripts/mkmodel-volume.sh build/models build/model.raw

# 2b) 또는 이미지에 넣기
APPS=build/apps scripts/build.sh initramfs
```

`scripts/build-app.sh`는 x86-64 리눅스 빌드 호스트에서 돈다(Docker, `scripts/build.sh images`가 만든 `llmos-elixir` 이미지, 화면이 있으면 `build/flutter-engine`). `LOCAL=1`은 호스트의 `mix`로 OTP 부분만 빨리 만들어 본다(호스트 Elixir 버전이 이미지와 다를 수 있으므로 시험용).

부팅하면 시리얼 콘솔에 앱마다 한 줄이 나온다:

```text
LLMOS app          hello  kind=otp  version=0.1.0  screen=yes  isolation=none
```

허락을 기다리거나 실패하면 `app_failed`와 이유, 잘못된 패키지는 `app_skipped`와 이유가 나온다. `GET /v1/llmos/apps`에도 같은 상태가 있다.

## 6. 예제: hello

[`examples/apps/hello`](../../examples/apps/hello)는 이 계약의 모든 부분을 조금씩 쓴다.

- `Hello.Router`(OTP, `otp.plug`): `GET /apps/hello/`는 앱이 받은 설정을, `POST /apps/hello/ask {"question": ...}`은 llm-os의 모델에 `/v1/chat/completions`(Unix 소켓)로 물어 `{"answer", "followups": [3개]}`를 돌려준다.
- `screen/`(Flutter): 질문을 치면 답과 후속 질문 칩이 나오고, ↑↓로 칩을 골라 Enter로 이어 묻는다. Esc는 홈 화면.

QEMU(Asterinas, 데이터 볼륨에 hello와 Qwen2.5 0.5B)에서 찍은 화면이다. 홈 화면에 앱 목록이 나오고, 고르면 flutter_fb가 hello 화면으로 바뀐다. 머리글의 `API socket ok · loopback ok`는 앱이 `LLMOS_API_SOCKET`과 `127.0.0.1:8081` 둘 다로 llm-os에 닿았다는 뜻이다. 마지막 장은 앱이 `/v1/chat/completions`로 받은 답이다. 이 실행에서는 0.5B 모델이 후속 질문 목록을 만들지 못해 칩이 비어 있다(앱은 빈 목록을 그대로 보여 준다; 빌드 호스트 부하로 생성 속도가 0.1~0.2 tok/s였다). 칩 고르기는 `screen/test/keys_test.dart`, 목록 파싱은 `Hello.LLM.questions/1` doctest가 확인한다.

| 홈 화면 | hello 화면 | 답 |
|---|---|---|
| ![home](../images/apps-qemu-home.png) | ![hello](../images/apps-qemu-hello.png) | ![answer](../images/apps-qemu-hello-answer.png) |

`exec` 경로는 외부 비공개 앱(Go 정적 실행 파일 하나, `kind=exec`)으로 같은 QEMU 구성에서 확인했다. 데이터 볼륨의 `apps/`에 넣고 부팅하면, 바이너리가 Asterinas에서 그대로 돈다. 앱은 `LLMOS_APP_SOCKET`에서 리슨하고 `127.0.0.1:8081`의 `/v1/models`와 `/v1/chat/completions`를 부른다. 화면을 붙인 상태에서는 홈 → 앱 화면 → 대화와 후속 질문 칩 → Esc 홈 순서로 동작했다. 비공개 앱이라 그 화면은 여기 싣지 않는다. 그 앱처럼 HTML 화면만 있는 앱은 홈에서 열 수 없다. 이미지에 브라우저가 없으므로, 기기 화면에 나오려면 Flutter `screen`을 함께 넣어야 한다.

## 7. 남은 일

1. **앱별 권한 늘리기.** `permissions`의 `network`와 `unconfined`([security-layers](../security-layers.ko.md)).
2. **앱 설치·삭제 API.** 지금은 데이터 볼륨에 파일을 넣고 다시 부팅한다.
3. **가둔 앱의 `network` 허락**, 한 번에 끊기, 화면 프로세스 가두기. 순서는 [security-layers](../security-layers.ko.md) 6절에 있다.
4. **마이크의 허락 질문과 사용 중 표시**(3.4, [device-connections](../device-connections.ko.md) 9절), 마우스·터치 입력.
