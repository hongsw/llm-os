# 서명된 관리 토큰 (계약, 2026-12-23)

M4 승인은 공유 비밀(`llmos.admin_token` 또는 `/data/llmos/admin_token`)을 헤더 값과 상수 시간으로 비교했다. 이 문서는 그것을 **서명된 관리 토큰**으로 바꾸는 약속이다. 계약 PR #54(2026-12-23 주인 승인) 뒤 구현 PR에서 코드를 맞췄다: 검증 `LlmOs.AdminToken`, 라우터 `admin_ok/3`, 서명 도구 [`tools/admin-token.exs`](../tools/admin-token.exs), 시험 `app/test/admin_token_test.exs`와 `gateway_test`·`setup_api_test`·`task_test`·`approval_property_test`의 토큰 시험.

원본 파일:

| 무엇 | 파일 |
|---|---|
| 토큰 속 내용(페이로드)의 모양 | [`app/priv/schemas/llmos-admin-token.v1.schema.json`](../app/priv/schemas/llmos-admin-token.v1.schema.json), 통과 예시 [`specs/admin-token/examples/`](../specs/admin-token/examples/), 거절 예시 [`specs/admin-token/invalid/`](../specs/admin-token/invalid/) |
| HTTP에서의 쓰임과 거절 응답 | [`specs/openapi/llmos.v1.yaml`](../specs/openapi/llmos.v1.yaml)의 `AdminToken` 파라미터, `Error.error.code`, `AuditEntry.admin` |
| 승인 모델 | [`specs/tla/Approval.tla`](../specs/tla/Approval.tla)의 `Approve(r, t)`, 반례 `OldNoExpiry.cfg`·`OldNoScope.cfg`·`OldNoTarget.cfg` ([설명](formal/approval.md) 10절) |

## 1. 왜 바꾸나

공유 비밀에는 세 가지 약점이 있다.

1. **기계가 비밀을 들고 있다.** `/data/llmos/admin_token`을 읽을 수 있는 것은 누구든 관리자가 된다. 승인 경계의 전제는 "에이전트(모델, 앱)가 관리 권한에 닿지 못한다"인데, 비밀이 같은 기계의 디스크에 있다.
2. **끝이 없다.** 한 번 새면 파일을 바꿀 때까지 영원히 통한다.
3. **무엇이든 된다.** 승인, 백엔드 바꾸기, 작업 제출, 그리고 PR #52의 외부 판정 제출까지 한 비밀로 된다. 외부 판정기(CI, 코디네이터)에게 판정 제출 권한만 주고 싶어도 줄 수가 없다. 판정기에게 비밀을 주면 판정기가 설정 변경도 승인할 수 있다.

서명된 토큰은 이 셋을 고친다: 기계는 **공개 키만** 갖고(1), 토큰마다 **만료**가 있고(2), 토큰마다 **범위**가 있다(3).

## 2. 모양

헤더는 그대로 `x-llmos-admin-token` 하나다. 새 통신 방식이나 새 경로는 없다.

```
x-llmos-admin-token: llmos1.<payload>.<signature>
```

- `<payload>`: 아래 JSON 객체(UTF-8)를 base64url(패딩 없음)로.
- `<signature>`: ASCII 바이트 `llmos1.<payload>` 전체에 대한 **Ed25519** 서명을 base64url(패딩 없음)로. 앞의 `llmos1.`까지 서명하므로 다른 용도의 서명을 이 토큰으로 돌려쓸 수 없다.

```json
{"llmos_admin_token": 1, "kid": "2026-12a", "scope": ["approve"], "sub": "appr_5f2c9e1a",
 "iat": 1798012800, "exp": 1798013100, "jti": "q7Vb2kXn9LpA"}
```

| 필드 | 뜻 |
|---|---|
| `llmos_admin_token` | 형식 번호, `1` |
| `kid` | 검증할 공개 키 이름(3절) |
| `scope` | 할 수 있는 일(4절). 하나 이상 |
| `sub` | 선택. 승인 id 하나(`approve`) 또는 작업 id 하나(`tasks.verdict`)에 묶는다. 있으면 `scope`는 그 하나만 |
| `iat`, `exp` | 발급·만료 시각(유닉스 초). `exp - iat`는 **3600초 이하** |
| `jti` | 발급자가 고른 무작위 id. 감사 기록에 남는다(6절) |

모르는 필드가 있으면 거절한다(`additionalProperties: false`). 이 스키마는 llm-os 안 검사기(`LlmOs.Schema`)가 아는 키워드만 써서, 기계가 같은 파일로 페이로드를 검사한다.

### 왜 Ed25519인가 (HMAC이 아니라)

- **새 의존성 없음.** OTP `:crypto`의 `:crypto.verify(:eddsa, :none, msg, sig, [pub, :ed25519])` 하나다. 이미지의 OpenSSL(Alpine `openssl-libs-static`, 3.x)이 Ed25519를 지원한다. JSON은 Elixir 내장 `JSON`, base64url은 `Base.url_decode64/2`.
- **기계에 서명 키가 없다.** HMAC은 검증 키가 곧 서명 키라, 기계 디스크의 키로 토큰을 새로 만들 수 있다. 공유 비밀과 같은 약점(1절의 1)이 남는다. Ed25519는 기계가 공개 키만 갖는다. 기계가 통째로 읽혀도 새 토큰은 만들 수 없다.
- JWT 라이브러리를 쓰지 않는 이유: 의존성이 늘고, `alg` 고르기 같은 선택지가 공격면이 된다. 여기서는 알고리즘이 형식 번호(`llmos1`)에 고정이다.

## 3. 키와 키 교체

기계가 믿는 공개 키 목록:

- 파일 `/data/llmos/admin_keys` (`llmos.admin_keys_file=`로 바꿈). 한 줄에 키 하나:

  ```
  # kid      종류     공개 키(32바이트, base64url)
  2026-12a   ed25519  Xb3k...
  judge-ci   ed25519  9QfA...
  ```

- 또는 부팅 인자 `llmos.admin_key=<kid>:<base64url 공개 키>` (키 하나).

요청마다 파일을 다시 읽는다(지금 `secret/3`과 같다). 그래서 재부팅 없이:

- **교체:** 새 줄을 더한다 → 새 키로 서명하기 시작한다 → 최대 수명(3600초)이 지나면 옛 줄을 지운다. 그 사이 두 키가 모두 통한다.
- **폐기:** 줄을 지우면 그 키로 서명한 모든 토큰이 즉시 죽는다.
- **나눠 주기:** 사람 관리자 키와 CI 판정기 키를 따로 둘 수 있다. 다만 범위는 키가 아니라 토큰에 있다. CI 키로 `approve` 토큰을 서명하는 것을 막고 싶으면 그 키를 CI에만 두고 CI가 `tasks.verdict` 토큰만 만들게 한다. 키별 범위 제한은 이번 계약에 없다(9절).

**비밀 키는 기계에 두지 않는다.** 관리자의 컴퓨터나 CI 비밀 저장소에 둔다. 서명 도구는 [`tools/admin-token.exs`](../tools/admin-token.exs)다(Elixir 1.18 이상, OTP `:crypto`만 씀).

```sh
elixir tools/admin-token.exs keygen 2026-12a ~/.llmos          # 키 만들기. 출력 한 줄을 기계의 admin_keys에
elixir tools/admin-token.exs sign ~/.llmos/2026-12a.key approve --sub appr_5f2c9e1a --ttl 300
```

OpenSSL 3으로도 만들 수 있다(`openssl genpkey -algorithm ed25519`, `openssl pkeyutl -sign -rawin`).

## 4. 범위

| `scope` | 허락하는 요청 | `sub` |
|---|---|---|
| `approve` | `POST /v1/llmos/approvals/{id}`의 `{"decision": "approve"}` | 있으면 그 `{id}`만 |
| `setup` | 네트워크에서의 `POST /v1/llmos/setup`. 로컬에서도 업스트림 주소나 키를 바꿀 때([setup-approval](setup-approval.ko.md), 계약 초안) | 쓸 수 없음 |
| `tasks.submit` | 네트워크에서의 `POST /v1/llmos/tasks` | 쓸 수 없음 |
| `tasks.verdict` | `POST /v1/llmos/tasks/{id}/external_verdict` (계약 PR #52) | 있으면 그 작업 `{id}`만 |
| `devices` | `POST /v1/llmos/devices/grants`의 `granted: true`(로컬에서도, [device-connections](device-connections.ko.md)) | 쓸 수 없음 |

바뀌지 않는 것:

- **거절(`deny`)에는 토큰이 필요 없다.** 아무것도 바꾸지 않기 때문이다.
- 로컬의 면제는 **홈 화면**에만 있다. 앱은 네트워크의 클라이언트처럼 토큰이 필요하고, 거절에도 필요하다([security-layers 3.3절](security-layers.ko.md#33-신원과-로컬-api)). 홈 화면은 지금과 같다: `setup`과 `tasks` 제출은 로컬에서 토큰 없이 되고(단 `setup`의 업스트림 주소·키 변경은 로컬에서도 토큰이 필요하다, [setup-approval](setup-approval.ko.md)), **승인은 로컬에서도 토큰이 필요하다.** 외부 판정 제출은 #52대로 로컬도 면제 없음.
- 토큰은 헤더로만 통한다. 본문, 도구 인자, 대화 속 토큰은 지금처럼 아무 힘이 없다(`ToolLoop`, 도구 표 스키마의 `additionalProperties: false`).

## 5. 만료와 시계

- `exp - iat ≤ 3600`. 넘으면 서명이 맞아도 `token_invalid`.
- 시계 차이 60초를 허용한다: `iat > now + 60`이면 `token_not_yet_valid`, `now ≥ exp + 60`이면 `token_expired`.
- **시계가 틀린 기계.** 게스트에 맞는 시계가 있다는 보장이 없다. 기계 시각이 2026-01-01 전이면 만료를 판단할 수 없으므로 서명된 토큰을 모두 `clock_unset`으로 거절한다(받아 주는 쪽으로 추측하지 않는다). 게스트에서 잰 결과와 정한 규칙은 아래 "게스트 시계(2026-12-25 측정)"에 있다.
- 같은 토큰을 만료 전에 여러 번 쓰는 것(재사용)은 막지 않는다. 대신 승인은 원래 한 번만 받는다(`Control.take/1`, TLA+ `OneApprovalOneRun`), 외부 판정도 한 번만 받는다(#52). `sub`로 묶으면 다른 승인에 못 쓴다. `jti` 기억 목록은 이번 계약에 없다(9절).

### 게스트 시계 (2026-12-25 측정)

**잰 것.** [`scripts/clock-test.py`](../scripts/clock-test.py)로 4090 머신(KVM, QEMU 10.0.13)에서 main(d8539fb) 이미지를 Asterinas와 linux-min으로 부팅했다. 경우마다 QEMU의 하드웨어 시계(RTC, `-rtc`)를 다르게 두고, 응답의 `date` 헤더로 게스트 시계를 읽고, 호스트의 실제 시각으로 서명한 `setup` 토큰 다섯 개를 네트워크로 보냈다(받히면 본문이 틀려 400이고 아무것도 바뀌지 않는다). 두 커널의 결과가 같았다.

| 경우 (RTC) | 게스트 시계 − 실제 | 새 토큰 (iat=지금, 300초) | 10분 전 만료 | 2시간 전 만료 | 5시간 전 만료 | 2시간 뒤 발급 |
|---|---|---|---|---|---|---|
| UTC (QEMU 기본) | −1~−2초(측정 오차) | **통과** | `token_expired` | `token_expired` | `token_expired` | `token_not_yet_valid` |
| 현지 시각, UTC+9 (한국 호스트의 VirtualBox 기본) | +32398초(+9시간) | `token_expired` | `token_expired` | `token_expired` | `token_expired` | `token_expired` |
| 현지 시각, UTC−5 | −18002초(−5시간) | `token_not_yet_valid` | `token_not_yet_valid` | `token_not_yet_valid` | **통과** | `token_not_yet_valid` |
| 설정 안 됨 (2020-01-01) | 2020-01-01 | `clock_unset` | `clock_unset` | `clock_unset` | `clock_unset` | `clock_unset` |
| 하루 앞 | +86397초 | `token_expired` | `token_expired` | `token_expired` | `token_expired` | `token_expired` |

알게 된 것:

1. **게스트는 RTC를 UTC로 읽고 그대로 믿는다.** Asterinas도 linux-min도 부팅 때 CMOS RTC 값을 벽시계로 쓰고, NTP도 시간대 보정도 없다. RTC가 맞으면 시계도 맞다(QEMU 기본 `-rtc base=utc`가 그렇다). Asterinas에서 부팅 뒤 15분 동안 차이가 −2초에서 −1초로, 흐름(드리프트)은 보이지 않았다(`CLOCK_WAIT=900`). 시계가 맞으면 토큰 검사는 계약대로 된다.
2. **VirtualBox는 기본으로 RTC를 호스트 현지 시각에 둔다.** 기준 VM `llmos-nucboxg3-qwen05b-vbox-v020`(NucBox G3, Windows 시간대 Korea Standard Time)은 `rtcuseutc="off"`였다(2026-12-25 `VBoxManage showvminfo`로 확인). 그래서 그 게스트의 시계는 9시간 빠르고, **정상 토큰이 모두 `token_expired`로 거절된다**(수명이 최대 3600초라 9시간을 넘을 수 없다). 위 UTC+9 줄이 그것을 QEMU로 재현한 것이다.
3. **시계가 늦으면 만료된 토큰이 통과한다.** UTC보다 서쪽 호스트(예: UTC−5)의 같은 설정, 또는 RTC가 몇 시간 늦은 실기에서는 새 토큰은 `token_not_yet_valid`로 막히고, 대신 **그만큼 전에 발급된 만료 토큰이 통과한다**(5시간 전 만료 토큰 400). 엿들은 옛 토큰을 다시 쓸 수 있다는 뜻이고, TLA+로는 `OldNoExpiry`(만료 검사 없음)와 같은 상황이다. 빠른 시계는 거절만 늘린다(서비스 거부이지 권한 상승은 아니다).
4. **설정 안 된 시계는 `clock_unset`으로 막힌다.** 2026-01-01 하한이 의도대로 동작한다.

**정한 규칙.**

- **시계는 하이퍼바이저가 맞춘다.** [`scripts/run-virtualbox.ps1`](../scripts/run-virtualbox.ps1)이 VM을 만들 때와 기존 VM을 다시 쓸 때 `--rtc-use-utc on`을 준다. [`scripts/run.sh`](../scripts/run.sh)는 `-rtc base=utc`를 명시한다(`QEMU_RTC`로 바꿀 수 있다, 실험용). 손으로 만든 VM은 "하드웨어 시계를 UTC로"(VirtualBox: 시스템 → 마더보드)를 켠다. 실기에서 Windows와 같이 쓰는 디스크는 RTC를 현지 시각으로 두므로 같은 문제가 난다.
- **판정은 계약 그대로 기계 시계로 한다.** 허용 오차 60초, 2026-01-01 전이면 `clock_unset`. 바꾸지 않았다.
- **시계가 보이게 한다.** 부팅 줄 `LLMOS listening`에 `clock=<UTC ISO 8601>`이 붙는다. 시리얼 콘솔에서 바로 시계를 볼 수 있다. 그리고 부팅 때 `LlmOs.AdminToken.warn_clock/0`이 시계가 2026-01-01 전이면(`clock_unset`이 날 것), 또는 **이미지가 빌드된 시각보다 이르면**(그만큼은 확실히 늦다, 그만큼 지난 토큰이 통과할 수 있다) 경고를 남긴다. 늦은 정도가 이미지 나이보다 작거나 시계가 빠르면 기계는 알 수 없다(비교할 시간원이 없다).
- **알아 둘 신호.** 관리자가 방금 만든 토큰이 `token_expired`면 기계 시계가 빠르고, `token_not_yet_valid`면 늦다(관리자 쪽 시계가 맞다면). 늦다는 신호를 보면 그 기계는 옛 토큰도 받을 수 있는 상태이니 시계부터 고친다. 그동안은 공유 비밀(전환 기간)로 승인할 수 있다.

**하지 않은 것과 이유.**

- *서명된 `iat`로 기계 시계를 끌어올리기.* 정상 서명된 토큰의 `iat − 60`은 "지금은 적어도 이 시각"이라는 관리자의 말이니, 그 최댓값을 단조 시계로 이어 가며 `exp` 판정에 쓰면 늦은 시계에서 옛 토큰을 막을 수 있다. 그런데 기계는 "내 시계가 늦다"와 "관리자 시계가 빠르다"를 구별할 수 없다. 관리자 노트북이 10분 빠른 채로 한 번 토큰을 보내면 기계는 그 뒤 재부팅 때까지 정상 토큰을 모두 만료로 거절한다. 기존 시험의 `gateway_test`가 보내는 `iat = now + 600` 토큰 하나만으로도 같은 테스트 실행의 뒤 시험들이 만료로 거절되는 구조다. 받아 주는 쪽은 넓히지 않지만 한 번의 실수가 재부팅까지 가는 잠금이 되어 넣지 않았다.
- *시계를 믿을 수 없으면 거절(하한을 이미지 빌드 시각으로 올리기), 거절의 감사 기록, `status`에 기계 시계 노출.* 모두 `clock_unset`의 뜻(OpenAPI `Error.error.code` 설명: "2026-01-01 전"), 감사 항목의 `change` 목록, `status` 응답을 바꾸는 계약 변경이다. 위 설정 수정만으로 측정한 문제(2·3)가 없어지므로 이번에는 열지 않았다. 필요하면 계약 PR로 한다.
- *NTP·시간대.* 게스트에 네트워크 시간 동기화를 넣는 것은 별도 일이다(승인 경계 밖의 네트워크 의존이 생긴다).

## 6. 감사

승인으로 바뀐 설정의 감사 항목(`GET /v1/llmos/audit`)에 `admin`이 붙는다(v1 안의 필드 추가).

```json
"admin": {"method": "signed", "kid": "2026-12a", "jti": "q7Vb2kXn9LpA"}
"admin": {"method": "secret"}
```

토큰 자체는 어디에도 기록하지 않는다. 키를 폐기했을 때 그 키로 무엇이 승인됐는지 감사 로그에서 찾을 수 있다.

## 7. 거절 응답

모두 **403 `permission_error`**(지금과 같은 상태 코드)이고, `error.code`가 새로 붙는다. 바뀌는 것이 없고 승인은 그대로 기다린다(지금과 같다).

| `error.code` | 언제 |
|---|---|
| `admin_key_missing` | 공개 키도 공유 비밀도 없음. 아무것도 승인할 수 없다(지금의 "this machine has no admin token") |
| `token_missing` | 헤더가 없음 |
| `token_invalid` | 형식, 페이로드(스키마), 모르는 `kid`, 서명, 수명 3600초 초과. **위조의 어느 부분이 틀렸는지 알려 주지 않으려고 하나로 묶는다** |
| `token_expired` | 만료 |
| `token_not_yet_valid` | `iat`가 미래 |
| `token_scope` | 범위에 이 요청이 없음, 또는 `sub`가 이 id가 아님 |
| `secret_disabled` | `llmos.admin_auth=signed`인데 공유 비밀을 보냄 |
| `clock_unset` | 기계 시계가 2026-01-01 전 |

`message`는 사람이 읽는 영어 한 줄이다. 클라이언트는 `code`로 판단한다. 지금 클라이언트(화면, 측정 스크립트)는 403만 보므로 영향이 없다.

## 8. 공유 비밀과의 호환, 전환 기간

| 단계 | 언제 | 공유 비밀 | 서명된 토큰 |
|---|---|---|---|
| 0 (지금) | 구현 전 | 받음(모든 범위) | 없음 |
| 1 (전환) | 구현 PR 머지부터 | **받음**(모든 범위, 감사에 `"method": "secret"`) | 받음 |
| 2 | 주인이 정하는 날, 별도 계약 PR | `llmos.admin_auth=signed`가 기본. 받지 않음(`secret_disabled`) | 받음 |
| 3 | 그 뒤 별도 계약 PR | 코드와 문서에서 지움 | 받음 |

- 헤더 값이 `llmos1.`로 시작하면 서명 토큰으로, 아니면 공유 비밀로 본다. 공유 비밀이 우연히 `llmos1.`로 시작하면 서명 토큰으로 검사되어 거절되니, 그런 비밀은 바꿔야 한다(구현 PR이 시작할 때 경고 로그).
- 1단계 동안 `llmos.admin_auth=` 로 고를 수 있다: `both`(기본), `signed`(공유 비밀 거절), `secret`(서명 토큰을 보지 않음, 문제가 생겼을 때 되돌리기용).
- 측정 스크립트(`scripts/*-test.py`)와 화면은 1단계에서 바꾸지 않아도 된다. 2단계 전에 서명 토큰으로 옮긴다.

## 9. 이번 계약에 없는 것

- 키별 범위 제한(`admin_keys`의 셋째 칸 이후). 필요하면 v1 안에서 선택 칸으로 더할 수 있다.
- `jti` 재사용 막기(기억 목록). 승인·외부 판정은 원래 한 번만 받으므로 지금은 `sub`와 짧은 수명으로 충분하다고 본다.
- 기계 묶기(`aud`). 기계마다 다른 키를 쓰는 것으로 대신한다. 같은 키를 여러 기계에 두면 한 기계의 토큰이 다른 기계에서도 통한다.
- TLS. 토큰은 여전히 평문 HTTP로 다닌다(PLAN 8절 "인증·TLS 없음"). 다만 엿들은 토큰은 길어야 1시간, `sub`가 있으면 그 승인 하나에만 쓰인다. 공유 비밀은 엿들으면 끝이다.

## 10. 외부 판정 제출(#52/#53)과 영구 저장(#55/#57)

#52(계약)와 #53(구현)은 외부 판정 제출 `POST /v1/llmos/tasks/{id}/external_verdict`를 더하고, 거기에 관리 토큰을 요구한다(로컬도 면제 없음, "거짓" 판정에도 필요). 2026-12-24에 main에 들어왔다.

- 이 계약은 그 경로의 범위를 `tasks.verdict`로 정한다(`sub`가 있으면 그 작업 id만). 외부 판정기(CI, 코디네이터)에게 승인 권한 없이 판정 권한만 줄 수 있게 하는 것이 이 범위의 목적이다. 구현 PR이 main을 합치면서 그 경로의 토큰 검사를 `tasks.verdict` 범위로 바꿨다.
- 판정 감사 항목(`change: external_verdict`)에도 승인처럼 `admin: {method, kid, jti}`가 붙는다. 영구 저장(#55/#57)이 켜져 있으면 감사 줄 그대로 데이터 디스크에 남고 재부팅 뒤에도 같다(`task_test`의 "signed verdicts and approvals are recorded…" 시험). 토큰 문자열은 디스크에도 없다.
- #52의 TLA+(`Task.tla`의 `OldAgentVerdict`)는 "토큰 없이 누구나 보냄"을 반례로 둔다. 범위 검사는 이 PR의 `Approval.tla`에서 `OldNoScope`로 본다(판정기 토큰으로 승인하면 `ApprovedOnlyByAdmin` 위반). `Task.tla`는 건드리지 않는다.
