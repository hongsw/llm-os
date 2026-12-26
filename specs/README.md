# 계약 목록

llm-os의 바깥과 맞닿는 약속(계약)과 그 원본 파일, 검사 방법, 바꾸는 절차를 한곳에 적는다. 계약은 구현보다 먼저 바뀐다. 코드가 계약과 다르면 코드가 틀린 것이다.

## 1. 계약

| 계약 | 원본 파일 | 버전 | 기계 검사 | 소유자 |
|---|---|---|---|---|
| 앱 매니페스트 `llmos-app` | [`app/priv/schemas/llmos-app.v1.schema.json`](../app/priv/schemas/llmos-app.v1.schema.json), 사람용 설명 [`docs/apps/README.md`](../docs/apps/README.md) | v1 고정. 매니페스트의 `"llmos_app": 1`이 `const`다. 필드를 빼거나 뜻을 바꾸면 v2(새 파일), 선택 필드 추가는 v1 안에서 할 수 있다 | CI `contracts`: 메타스키마 검사, `examples/apps/*/llmos-app.json` 검사. 실행 중: `LlmOs.Apps.Manifest`, `mix test`(`apps_test`, `schema_test`) | @hongsw |
| 내장 도구 표 `llmos-tools` | [`app/priv/schemas/llmos-tools.v1.json`](../app/priv/schemas/llmos-tools.v1.json)(표), [`llmos-tools.v1.schema.json`](../app/priv/schemas/llmos-tools.v1.schema.json)(표의 모양), 설명 [`docs/schemas.md`](../docs/schemas.md) | v1 고정(`"llmos_tools": 1`). 도구 추가는 v1 안에서, 기존 도구의 인자·효과·승인을 바꾸는 것은 계약 변경. 바꾸는 도구는 `postcondition`(적용 뒤 참이어야 할 것, 파생 작업의 `done_when` 원본)이 필수 | CI `contracts`: 메타스키마 검사, 표 ← 스키마. 컴파일 시 검사(틀리면 빌드 실패), `mix test`(`tools_test`, `schema_test`) | @hongsw |
| 승인 상태 기계 (TLA+) | [`specs/tla/Approval.tla`](tla/Approval.tla)와 같은 디렉터리의 `*.cfg`(검사 설정, `Old*.cfg`는 고친 버그가 다시 잡히는지 보는 반례용, `ApprovalRestart.cfg`와 `OldRestart*.cfg`는 `Store`·`Control`·`Task` 중 하나만 다시 시작하는 경우: [`docs/persistence.ko.md`](../docs/persistence.ko.md) 14절), 실행 [`specs/tla/check.sh`](tla/check.sh), 설명 [`docs/formal/approval.md`](../docs/formal/approval.md) | 버전 표시 없음. 모델이 바뀌면 `docs/formal/approval.md`에 날짜와 이유를 적는다 | CI `tla`(`.github/workflows/tla.yml`, TLC 전 상태 탐색), CI `test`(`mix test`: `approval_property_test`, `claim_check_test`) | @hongsw |
| OpenAI 호환 API | [`specs/openapi/llmos.v1.yaml`](openapi/llmos.v1.yaml)의 `openai` 태그: `GET /v1/models`, `POST /v1/chat/completions` | v1(경로의 `/v1`). OpenAI가 정한 필드는 따르고, llm-os가 더한 것은 `llmos` 필드와 `x-llmos-*` 헤더에만 둔다 | CI `contracts`: OpenAPI 3.1 스키마 검사. CI `test`(`mix test`의 `openapi_test`): 라우터 경로·메서드 ↔ 문서 일치 | @hongsw |
| llm-os API `/v1/llmos/*` | 같은 파일의 `llmos` 태그(status, tools, approvals, audit, tasks(`external_verdict` 포함), setup(첫 화면의 시간대 `tz`·`timezones`, 설명 [`docs/timezone.ko.md`](../docs/timezone.ko.md)), apps, screen. 감사 항목의 `change: external_verdict`도 여기. 채팅 요청의 `llmos.task_id`, 응답의 `llmos.tool_calls[].audit_seq`, `llmos.claim_check`, `llmos.task`, 감사 항목의 `task_id`도 여기), 그리고 `/`, `/healthz`, `/apps/{id}/...`(`machine` 태그) | v1. 응답에 필드를 더하는 것은 v1 안에서, 빼거나 뜻을 바꾸면 계약 변경 | 위와 같음 | @hongsw |
| 화면 ↔ Elixir 소켓 `/tmp/llmos.sock` | 소켓 위 메시지는 **HTTP 그 자체**다: 같은 라우터를 `LlmOs.Display.Local`로 연다. 그래서 원본은 위 OpenAPI 파일이다. 로컬일 때만 다른 동작(`api_key` 면제, `apps/{id}/open`·`screen/home` 허용, `setup` POST의 토큰 면제)도 그 파일에 적었다. 별도로 BEAM → `flutter_fb` 표준입력 한 줄 메시지(`c:<문자>`, `k:<키 이름>`, `q:`)가 있다. 원본은 [`native/flutter_fb/flutter_fb.c`](../native/flutter_fb/flutter_fb.c) 머리 주석과 `LlmOs.Display` | HTTP 쪽은 v1(위와 같음). 표준입력 줄 형식은 버전 표시 없음 | HTTP 쪽은 위와 같음. 화면이 실제로 부르는 경로(`ui/flutter/lib/api.dart`: status, setup GET/POST, apps, apps/{id}/open, chat/completions)는 모두 OpenAPI 문서에 있다. 표준입력 줄 형식은 **기계 검사 없음** | @hongsw |
| 서명된 관리 토큰 `llmos-admin-token` | 설명 [`docs/admin-token.ko.md`](../docs/admin-token.ko.md), 페이로드 [`app/priv/schemas/llmos-admin-token.v1.schema.json`](../app/priv/schemas/llmos-admin-token.v1.schema.json), 예시 [`specs/admin-token/examples/`](admin-token/examples/), 거절돼야 하는 페이로드 [`specs/admin-token/invalid/`](admin-token/invalid/), HTTP 쪽은 OpenAPI의 `AdminToken`·`Error.error.code`·`AuditEntry.admin`, 승인 모델은 `Approval.tla`의 `Approve(r, t)` | v1(`llmos1.` 접두어와 `"llmos_admin_token": 1`). 서명은 Ed25519 고정. 범위 추가·선택 필드 추가는 v1 안에서, 서명 방식이나 필드 뜻을 바꾸면 v2(`llmos2.`). 공유 비밀은 전환 기간 동안 받는다(설명 8절) | CI `contracts`: 메타스키마 검사, 예시 통과, `invalid/`는 모두 거절. CI `tla`: `Approval.cfg` 위반 없음, `OldNoExpiry`·`OldNoScope`·`OldNoTarget`은 각각 반례. `mix test`(`admin_token_test`: 위조·만료·범위 밖·시계·전환 모드, `gateway_test`·`setup_api_test`·`task_test`: HTTP에서 범위별 거절과 감사 기록, `approval_property_test`: 모델의 토큰 종류) | @hongsw |
| 작업 지시 `llmos-task` (**초안 v0, 고정 아님**) | [`app/priv/schemas/llmos-task.v1.schema.json`](../app/priv/schemas/llmos-task.v1.schema.json), 예시 [`specs/task/examples/`](task/examples/), 거절돼야 하는 지시 [`specs/task/invalid/`](task/invalid/), 상태 모델 [`specs/tla/Task.tla`](tla/Task.tla)와 `Task.cfg`·`Old*.cfg` 11개, 설명 [`docs/task-spec.ko.md`](../docs/task-spec.ko.md), 판정기 설계 [`docs/task-judge.ko.md`](../docs/task-judge.ko.md) | 초안. 파일 이름의 v1과 `"llmos_task": 1`은 고정할 때 쓸 번호이고, 주인이 고정하기 전에는 v1 안에서도 필드가 바뀔 수 있다. llm-os 안 판정기(`setting`·`audit`·`http`만)가 구현돼 있고, 나머지 술어는 `judge: "external"`(llm-os 밖)이고, 그 결과는 관리 토큰으로 `POST /v1/llmos/tasks/{id}/external_verdict`에 돌려준다(`$defs/externalVerdict`, 판정기 설계 7절). `contract.weakening`은 `"forbidden"`만 허용(계약 약화 금지) | CI `contracts`: 메타스키마 검사, 예시 통과, `invalid/`의 지시는 모두 거절돼야 함. CI `tla`: `Task.cfg` 위반 없음, 순진한 설계 11개(`OldTrustAgent`, `OldAgentCopy`, `OldNoBudget`, `OldNoRollback`, `OldAgentVerdict`, `OldNoRecheck`, `OldNoPersist`, 부품 재시작 `OldRestartForgets`, `OldRestartDropsGrant`, `OldRestartAwait`, `OldRestartNoFence`)는 각각 반례. 컴파일 시 스키마 검사, `mix test`(`task_test`: 예시 판정, `task_property_test`: 모델 대조) | @hongsw |
| 디스크 위 상태 `llmos-state` (**계약 초안**, 2026-12-23) | [`app/priv/schemas/llmos-state.v1.schema.json`](../app/priv/schemas/llmos-state.v1.schema.json)(줄 형식과 해시 사슬), 예시 [`specs/state/examples/`](state/examples/), 거절돼야 하는 줄 [`specs/state/invalid/`](state/invalid/), 설명 [`docs/persistence.ko.md`](../docs/persistence.ko.md)(저장 위치, 쓰는 순서, 재부팅 뒤 복원, 한도·회전, 손상·디스크 없음·쓰기 실패, 변조 감지). 재부팅은 `Approval.tla`(`OldMemoryAudit`)와 `Task.tla`(`OldNoPersist`)에 | v1(`"llmos_state": 1`). 모르는 번호의 파일은 읽지 않고 `broken`으로 알린다. 필드를 빼거나 뜻을 바꾸면 v2 | CI `contracts`: 메타스키마 검사, 예시 통과, `invalid/`는 모두 거절. CI `tla`: 위 두 반례. 구현 PR의 `mix test`(재부팅 흉내) | @hongsw |
| 메모리 압박 메시지 `llmos-pressure` (**계약 초안, 고정 아님**, 2026-12-24) | [`app/priv/schemas/llmos-pressure.v1.schema.json`](../app/priv/schemas/llmos-pressure.v1.schema.json)(Manager ↔ Engine 내부 메시지 `heartbeat`·`directive`·`response`, 도구 턴 규칙), 예시 [`specs/pressure/examples/`](pressure/examples/), 거절돼야 하는 메시지 [`specs/pressure/invalid/`](pressure/invalid/), 감사 항목 `change: kv_compressed`(`llmos-state` v1 `kvCompressed`, OpenAPI `AuditEntry.kv`), 상태 모델 [`specs/tla/Pressure.tla`](tla/Pressure.tla)와 `Pressure.cfg`·`Old*.cfg` 2개, 설명 [`docs/memory-pressure.ko.md`](../docs/memory-pressure.ko.md)(hysteresis, 도구 턴 규칙, 감사, 범위 밖, 후속 실험 E1·E2) | 초안(`"llmos_pressure": 1`은 고정할 때 쓸 번호). **BEAM 안의 메시지라 전송 형식이 없고 바깥 클라이언트에 보이지 않는다.** 바깥에서 보이는 것은 감사 항목 `kv_compressed` 하나(v1 안 추가). 도구 턴·승인 대기 턴에서는 압축을 거절(`tool_turn`)하고, 압축은 감사 항목을 먼저 쓴 뒤에만 한다. 구현은 `LlmOs.Pressure`(설명 9절) | CI `contracts`: 메타스키마 검사, 예시 통과, `invalid/`는 모두 거절(`specs/state/invalid/kv-compressed-*.json` 포함). CI `tla`: `Pressure.cfg` 위반 없음, 순진한 설계 2개(`OldCheckAtReceipt`: 턴을 도착 때만 봄, `OldSilentCompress`: 압축 뒤에 감사)는 각각 반례. `mix test`(`schema_test`의 `LlmOs.PressureSchemaTest`: `LlmOs.Schema`로 같은 예시 검사, `pressure_test`, `pressure_property_test`: 모델의 두 규칙을 `LlmOs.Pressure.Gate`에) | @hongsw |

소유자는 저장소 소유자 한 사람이다. [`.github/CODEOWNERS`](../.github/CODEOWNERS)가 `specs/`, `app/priv/schemas/`, `docs/formal/`, OpenAPI 파일, 그리고 이 관문 자체(CODEOWNERS, `contracts.yml`)를 소유자 리뷰 대상으로 묶는다.

## 2. 검사 도구와 버전

| 도구 | 버전 | 어디서 | 라이선스 |
|---|---|---|---|
| [check-jsonschema](https://github.com/python-jsonschema/check-jsonschema) | 0.40.0 (CI에서 `pip install`, 저장소에 넣지 않음) | `.github/workflows/contracts.yml` | Apache-2.0 |
| OpenAPI 3.1 스키마 | `https://spec.openapis.org/oas/3.1/schema-base/2022-10-07` (날짜가 박힌 고정 URL. `schema-base`는 Schema Object까지 2020-12 방언으로 검사한다) | 같은 워크플로 | Apache-2.0 (OpenAPI Initiative) |
| 라우터 ↔ OpenAPI 대조 | `app/test/openapi_test.exs`, 새 의존성 없음 | `mix test`(CI `test`의 `mix-test`) | 저장소와 같음 |

라우터 대조 테스트는 YAML 라이브러리 없이 들여쓰기로 `paths:`를 읽는다. 그래서 OpenAPI 파일은 머리 주석의 배치 규칙(경로 키는 2칸, 메서드 키는 4칸)을 지킨다. 이미지에는 순수 BEAM 의존성만 들어가는 원칙(docs/PLAN.md 3절)과 별개로, 테스트 전용 의존성도 늘리지 않으려는 선택이다. 형식이 맞는지는 CI의 check-jsonschema가 본다.

`mix test`는 CI `test`(`.github/workflows/test.yml`, job `mix-test`)가 돌리므로 `openapi_test`도 PR마다 돈다.

## 3. 바꾸는 절차

1. **계약 PR을 먼저 연다.** 이 목록의 원본 파일만 바꾸고, 왜 바꾸는지, 호환이 깨지는지(v1 안인지 새 버전인지), 영향받는 쪽(앱, 화면, 외부 클라이언트, 게이트 스크립트)을 적는다. CI `contracts`가 통과해야 한다.
2. **소유자(@hongsw)가 승인하고 머지한다.** CODEOWNERS가 리뷰를 요청한다.
3. **구현 PR을 연다.** 계약 PR을 기준으로 코드를 맞춘다. 라우터 경로가 바뀌면 `openapi_test`가, 스키마가 바뀌면 컴파일 시 검사와 `mix test`가 계약과 어긋난 곳을 잡는다.

작은 변경(설명 문장 고침, 예시 추가)은 1과 3을 한 PR로 해도 되지만 소유자 승인은 그대로 필요하다. 계약 PR과 구현 PR을 한 번에 하더라도 PR 설명에 계약 변경 부분을 따로 적는다.

### 지금 막혀 있지 않은 것

- `main`에 브랜치 보호가 없다(2026-12-21 확인). 그래서 CODEOWNERS는 리뷰를 **요청**할 뿐 머지를 막지 않는다. 막으려면 소유자가 `main`에 "Require a pull request", "Require review from Code Owners", 필수 상태 검사 `contracts / schemas`, `test / mix-test`를 켜야 한다. 소유자 혼자인 저장소에서는 자기 PR을 스스로 승인할 수 없으므로, 켜면 작성자가 소유자 본인일 때 관리자 우회(bypass)가 필요하다.
- 표준입력 줄 형식(`c:`/`k:`/`q:`)과 TLA+ 모델 ↔ Elixir 코드의 대응은 사람이 맞춘다.
