# 완료 판정기 (초안, 2026-12-21)

[작업 지시 형식](task-spec.ko.md)의 `done_when`, `invariants`, `budget`을 누가 언제 평가하고, 결과를 어디에 남기는지 정한다. 규칙이 왜 필요한지는 TLA+ 모델 [`specs/tla/Task.tla`](../specs/tla/Task.tla)가 반례로 보인다(6절).

**구현(llm-os 안):** `LlmOs.Task.Judge`(봉인·린트·술어 평가·파생 지시), `LlmOs.Task.Machine`(상태 기계, `Task.tla`와 속성 테스트로 대조), `LlmOs.Task`(작업 보관과 라우터 연결). HTTP는 `/v1/llmos/tasks`([OpenAPI](../specs/openapi/llmos.v1.yaml)). 시험: `app/test/task_test.exs`(예시 (a)(b)를 실제로 판정), `app/test/task_property_test.exs`(모델 대조).

**경계(주인 결정 2026-12-21):** llm-os 안 판정기는 `setting`·`audit`·`http` 술어만 평가한다. 화면 조작·브라우저 조작(컴퓨터 유즈, 브라우저 유즈) 같은 검사와 `file`·`command`·`aggregate`는 llm-os 밖 외부 판정기의 몫이고, 지시에는 그 술어에 `"judge": "external"`만 적는다. llm-os의 도구 표와 판정기에는 화면·브라우저를 조작하는 도구나 술어를 넣지 않는다.

## 1. 원칙

1. **완료는 판정기만 말한다.** 에이전트의 "했습니다"는 판정에 쓰지 않는다. 에이전트가 하는 일은 "검사해 달라"고 넘기는 것(`hand_in`)뿐이다. M4가 승인을 대화 밖(헤더 토큰)에서만 받듯, 완료도 대화 밖에서 정한다.
2. **판정기는 봉인된 계약을 읽는다.** 지시를 발행할 때 `contract.sealed`에 든 필드를 정규 JSON으로 묶어 sha256을 남기고(`contract_sha256`), 그 사본만 평가한다. 에이전트가 자기 사본에서 술어를 빼거나 느슨하게 해도 판정은 그대로다.
3. **판정기는 에이전트 환경 밖에서 돈다.** 에이전트가 쓸 수 있는 파일·프로세스·대화 기록을 판정 근거로 쓰지 않는다. llm-os 안 판정기는 기계 자신의 상태(`LlmOs.Control`)와 자기 경로만 본다. `file`·`aggregate` 술어가 읽는 파일은 외부 판정기가 자기 작업 공간(체크아웃이나 결과 파일 사본)에서 읽는다.
4. **평가하지 못하면 거짓이다(fail closed).** 시간 초과, HTTP 오류, 파싱 실패, 포인터가 없음은 모두 `ok: false`이고 그 이유를 `observed`에 남긴다.
5. **예산에 닿으면 멈춘다.** 판정기가 걸음(도구 호출, 시간, 토큰, 시도)을 센다. 한도에 닿으면 다음 도구 호출을 허락하지 않고 `budget_exceeded`로 보고한다. 바꾼 것이 있으면 보고에 되돌림을 **제안**한다(`rollback_required: true`와 `rollback`). 판정기가 스스로 되돌리지 않는 이유: 되돌림도 변경이므로 기계가 혼자 돌리면 승인 없는 변경이 된다(M4 경계). 되돌림은 다른 변경처럼 관리자 승인을 받는다.

## 2. 무엇을 누가 언제 평가하나

| 시점 | 평가하는 것 | 결과 |
|---|---|---|
| 발행(`seal`) | 스키마 검사, 린트(아래), `contract_sha256` 계산, `at`에 `start`가 있는 불변식의 기준값(baseline) 기록 | 실패하면 지시를 받지 않는다. 에이전트는 일을 시작하지 않는다 |
| 도구 호출 직전(`step`) | `tools.allow`에 있는가, `tools.deny`의 `match`에 걸리는가(맞춰 보는 줄은 `도구이름 정규JSON인자`), `args`가 허용 범위인가, `approvals`의 `before`에 해당하는가, 예산이 남았는가 | 허락 / 승인 대기 / 거절. 거절은 그 호출만 막고(관리자에게 묻기 전에, 응답의 도구 기록에 `approval: "refused"`), 예산 초과는 작업을 멈춘다. 지시가 허락하지 않은 내장 도구는 아예 모델에게 내놓지 않는다 |
| 바꾸는 도구가 적용된 직후 | `at`에 `after_each_change`가 있는 불변식 | 하나라도 거짓이면 같은 걸음에서 `invariant_broken`으로 멈추고 되돌림을 제안한다 |
| 에이전트가 넘길 때(`hand_in`) | `done_when` 전부, `at`에 `before_report`나 `end`가 있는 불변식 | 모두 참이면 `done`. 아니면 시도가 남았을 때 다시 계획으로, 없으면 `failed`. llm-os 안의 것이 모두 참이고 `judge: external` 술어가 남으면 `awaiting_external_judge`에 머문다 |

**린트**(스키마로 못 적는 규칙): `source: "llmos-tools.v1"`인 도구 이름이 [도구 표](../app/priv/schemas/llmos-tools.v1.json)에 있는가. `args`가 표의 인자 스키마보다 넓지 않은가(좁히기만 허용). 표에서 `approval: admin`인 도구가 `approvals`에 없으면 판정기가 그 승인 지점을 스스로 더한다(빼는 것은 불가). `rollback.strategy: "undo_tool"`의 도구가 `allow`에 있는가. 술어 `id`가 지시 안에서 겹치지 않는가.

### 술어 종류별 평가

`judge`를 적지 않으면 `setting`·`audit`·`http`는 `llmos`, 나머지는 `external`이다. `file`·`command`·`aggregate`는 스키마가 `external`만 허용한다. 화면·브라우저 검사처럼 위 종류로 적을 수 없는 조건은 `check: "external"`과 `how`(외부 판정기가 할 일의 설명)로 적는다. 린트는 llm-os가 평가할 수 없는 술어(`http`의 바깥 URL 등)가 `judge: external` 없이 오면 지시를 받지 않는다.

| `check` | 판정기가 하는 일 | llm-os 안에서 | 바깥 워커 작업에서 |
|---|---|---|---|
| `setting` | `GET /v1/llmos/status`의 `settings.<key>`를 읽어 비교. 같은 BEAM 안이면 `LlmOs.Control`을 직접 부른다 | 가능 | 대상 기계의 API로 |
| `audit` | `GET /v1/llmos/audit`(`LlmOs.Control.audit/0`)의 항목을 `scope`로 거르고 `where`를 모두 만족하는 수를 센다 | 가능 | 대상 기계의 API로 |
| `http` | 요청을 직접 보내고 상태 코드·JSON·본문을 본다 | 기계 자신의 경로(`/`로 시작)에 `GET`·`HEAD`만. 네트워크를 거치지 않고 같은 라우터를 로컬로 부른다 | 가능 |
| `file` | 판정기 작업 공간의 파일. 경로가 작업 공간을 벗어나면 거짓 | **불가에 가깝다**: 이미지에 쓸 수 있는 디스크가 없다 | 가능 |
| `command` | `argv`를 셸 없이 실행하고 종료 코드·출력을 본다 | **불가**: BEAM은 외부 프로그램을 실행할 수 없다([PLAN](PLAN.md) 3절 제약 2) | 가능. 지시를 쓴 쪽(issuer)이 적은 명령만, 판정기 환경에서 |
| `aggregate` | 파일에서 표본 배열을 읽어 `fn`을 다시 계산하고 보고값과 비교. 표본 수가 `samples`와 같고 증거 배열의 각 칸이 비어 있지 않아야 참 | 위 `file`과 같음 | 가능 |

`aggregate`는 **다시 재지 않는다.** 측정은 흔들리므로(같은 커널의 첫 토큰이 공용 장비 부하만으로 2배 넘게 흔들렸다, [base-compare](base-compare.md)) 판정기가 한 번 더 재서 같은 값을 기대할 수 없다. 대신 보고한 중앙값이 기록한 표본에서 나왔는지, 실행마다 증거를 남겼는지만 본다. 표본 자체를 지어내는 것은 이것으로 막지 못한다(열린 질문, [task-spec](task-spec.ko.md) 7절).

`audit`의 `scope: "this_task"`는 감사 항목의 `task_id`가 이 작업의 id인 것이다. `since_start`는 봉인한 뒤의 모든 항목이다(누가 했든). `all: true`이면 범위 안의 모든 항목이 `where`를 만족해야 참이다.

## 3. 감사 로그와의 관계

[감사 로그](formal/approval.md)(8절)는 **기계가 실제로 한 변경**의 원본이다. 판정기는 그것을 쓰지 않고 읽기만 한다.

- 판정기의 `audit` 술어는 감사 로그를 읽는 질의다. 예시 (a)의 "이 작업의 승인으로 적용된 변경이 정확히 하나, temperature를 0.2로 바꾼 set"은 감사 로그에 대한 술어이고, `setting` 술어("지금 temperature가 0.2")와 함께 둔다. 하나는 일어난 일, 하나는 지금 상태다. 다른 대화가 사이에 같은 값을 넣었다면 `setting`만으로는 이 작업이 한 일인지 모른다.
- 판정기의 결과(술어별 `ok`, `observed`, 시각)는 감사 로그에 넣지 않는다. 감사 로그는 "바꾼 것"만 담는다는 뜻을 지키고(바뀌지 않은 시도도 넣지 않는다), 판정 기록은 작업 보고(`$defs/report`)에 둔다. 보고는 `audit_seq`로 감사 항목을 가리킨다.
- 작업 아래에서 적용된 변경의 감사 항목에는 `task_id`가 붙는다(주인 결정 2026-12-21, `AuditEntry`에 v1 안에서 더한 필드). 승인 id(`approval`)도 그대로 남는다.
- 감사 로그는 부팅 뒤 것만 있고 1,000줄을 넘으면 오래된 것을 버린다(`dropped`). 판정기는 시작할 때 `dropped`와 마지막 `seq`를 기록하고, 끝날 때 그 사이에 버려진 줄이 있으면 `audit` 술어를 거짓으로 본다(fail closed).

## 4. claim_check와의 관계

[`LlmOs.ClaimCheck`](formal/approval.md)(8절)는 모델 **답 문장**이 "바꿨다"고 말하는지 찾고 감사 로그와 대조해 표시한다. 문장 분류기라 틀릴 수 있다(PR #42 라벨 1,004건에서 정밀도 87%, 재현율 90%, 같은 데이터로 다듬었으므로 낙관적).

| | claim_check | 작업 판정기 |
|---|---|---|
| 무엇을 보나 | 모델 답 한 개의 글 | 봉인된 술어와 기계 상태 |
| 판정 근거 | 글에서 찾은 주장 ↔ 감사 로그 | 술어 평가 결과만. 글은 읽지 않는다 |
| 틀릴 수 있나 | 예(분류기) | 술어가 틀리게 쓰였을 수는 있어도, 평가는 결정적이다 |
| 하는 일 | 표시만, 막지 않음 | 완료·실패를 정한다 |

둘은 이렇게 이어진다. 판정기가 보고를 만들 때 에이전트가 쓴 `summary`를 claim_check와 같은 분류기(`LlmOs.ClaimCheck.claims/2`)로 읽어, "끝났다"고 말하는데 판정이 `done`이 아니면 `claim_check: "unverified"`, 맞으면 `"matches_verdict"`로 표시한다. 판정은 바뀌지 않는다. 채팅에서는 작업 없이 승인된 변경에도 기계가 도구 표의 사후조건으로 지시를 만들고(파생 작업, 5절), 답의 `llmos.claim_check`는 감사 로그와 함께 그 판정이 `done`일 때만 "바꿨다"를 인정한다(`claim_check.task`). TLA+ 모델의 `ClaimsMarked`가 이 규칙이다(모델에서는 에이전트의 주장 `claimed`가 주어진 사실이고, 실제로는 분류기가 정한다. Approval 모델 7절과 같은 틈).

정리하면 claim_check는 **완료 판정이 없는 대화**를 위한 사후 표시이고, 작업 지시가 있는 곳에서는 판정기가 완료를 정하고 claim_check는 에이전트 글이 판정과 어긋나는지 표시하는 데만 쓴다.

## 5. 인터페이스 (구현)

| 모듈 | 하는 일 |
|---|---|
| `LlmOs.Task.Judge` | `seal/1`(스키마 + 린트 + `contract_sha256` + 기준값 + `start` 불변식), `forbidden/3`(호출 직전 검사), `evaluate/2`·`evaluate_all/2`(술어 평가, fail closed, 결과는 `id`·`ok`·`observed`·`at`·`judge`), `derive/2`(파생 지시) |
| `LlmOs.Task.Machine` | 상태 기계. `Task.tla`의 동작마다 함수 하나(`plan`, `read`, `ask_approval`, `approve`, `deny`, `change`, `hand_in`, `check`, `budget_stop`). 모델 밖 확장 둘: 외부 판정 대기(`check`의 `external`), 승인했지만 바뀐 것이 없는 턴(`approval_unused`) |
| `LlmOs.Task` | 작업 보관(부팅 뒤 것만, 최대 256개), 시간·토큰 예산, 라우터와 연결 |

HTTP(계약 [OpenAPI](../specs/openapi/llmos.v1.yaml)):

| 경로 | 뜻 |
|---|---|
| `POST /v1/llmos/tasks` | 지시 발행(`seal`). 로컬 소켓이거나 관리 토큰. 실패하면 400과 이유 전부(`error.details`) |
| `GET /v1/llmos/tasks`, `GET /v1/llmos/tasks/{id}` | 상태(`plan`, `run`, `await`, `check`, `awaiting_external_judge`, `done`, `failed`), 술어 결과, 예산 사용량, 감사 `seq`, 끝났으면 `verdict` |
| `POST /v1/llmos/tasks/{id}/hand_in` | 에이전트가 검사를 청한다. 본문은 `summary`와 `agent_fields`뿐. 완료를 적는 필드는 없다. `plan`에서 넘기면(기계와 대화하지 않는 바깥 워커) 그 시도를 시작하고 넘긴 것으로 본다 |
| `POST /v1/chat/completions`의 `llmos.task_id` | 그 작업 아래에서 대화한다. 허락된 내장 도구만 내놓고, 금지된 호출은 승인 전에 거절하고, 변경은 `task_id`와 함께 감사 로그에 남는다. `llmos` 필드는 업스트림에 보내지 않는다 |

**파생 작업(모델이 완료 조건을 정하지 않는다).** 작업 없이 바꾸는 도구를 부른 턴이 승인 대기에 들어가면, 기계가 그 호출과 [도구 표](../app/priv/schemas/llmos-tools.v1.json)의 `postcondition`으로 지시를 쓴다. 호출마다 감사 술어(`change`, 바꾼 키의 `after` 값, 건드리지 않은 키는 `same_as`로 `before`와 같음), 바꾼 키의 `setting` 술어, 이 작업의 감사 항목 수, 걸음 1·시도 1 예산, 되돌림 도구(`undo`)를 쓴 `rollback`. 승인 뒤 턴이 끝나면 기계가 넘기고 판정한다. 결과는 응답의 `llmos.task`.

바깥 워커 작업(예시 (c))에서는 판정기가 코디네이터 쪽에서 돈다. `worker_done`을 받으면 외부 판정기가 `external` 술어를 평가하고, 그 결과를 워커의 보고 옆에 붙인다. 외부 판정 결과를 llm-os에 돌려주는 경로는 아직 없다(남은 일).

## 6. TLA+ 모델

[`specs/tla/Task.tla`](../specs/tla/Task.tla). 상태: `plan → run ⇄ await(승인 대기) → check → done`, 검사 실패이고 시도가 남으면 `plan`으로, 그 밖의 끝은 `failed`(보고 `failed`, `budget_exceeded`, `denied`, `invariant_broken`). 에이전트는 적으로 둔다. 아무 때나 "끝났다"고 말하고, 자기 사본의 술어를 빼고, 바꾸는 걸음이 불변식을 깰 수 있다.

| 불변식 | 뜻 |
|---|---|
| `NoFalseDone` | 봉인된 술어와 불변식이 모두 참이 아니면 `done` 보고는 없다 |
| `WithinBudget` | 걸음과 시도가 예산을 넘지 않는다(예산에 닿으면 멈춘다) |
| `FailedOffersRollback` | 바꾼 것이 있는데 실패로 끝난 작업은 보고에 되돌림을 제안한다(`rollback_required`) |
| `NoChangeWithoutApproval` | 변경 수 ≤ 승인 수(승인 하나에 변경 하나) |
| `ClaimsMarked` | 에이전트의 "끝났다"가 판정과 다르면 보고에 표시되고, 그런 것만 표시된다 |
| `ReportMatchesPhase` | 보고와 상태가 맞는다 |

`specs/tla/check.sh`가 다섯 설정을 돈다(술어 3개, 시도 2회, 걸음 예산 4). `Task.cfg`는 서로 다른 상태 22,552개, 위반 없음.

2026-12-21 구현에 맞춰 바꾼 것: (1) 실패는 되돌림을 **실행**하지 않고 **제안**한다(`rolledBack` → `rollbackReq`, `FailedIsClean` → `FailedOffersRollback`). 기계가 스스로 되돌리면 승인 없는 변경이기 때문이다. (2) 바꾸는 걸음과 불변식 검사가 한 걸음이다(`Change(w, i)`에서 불변식이 깨지면 같은 걸음에 `invariant_broken`). 따로 있던 `InvariantBroken` 동작은 없앴다. 구현이 적용 직후 같은 호출 안에서 검사하기 때문이다.

`app/test/task_property_test.exs`가 이 모델의 동작을 Elixir로 옮긴 사본과 `LlmOs.Task.Machine`을 임의 동작열 1,500개(각 최대 30걸음)에서 맞춰 본다. 켜짐 여부와 상태 변수가 같아야 하고, 걸음마다 모델의 불변식이 구현 상태에서 참이어야 한다.

순진한 설계 넷을 켜면 각각 반례가 나온다.

| 설정 | 바꾼 것 | 깨지는 불변식 |
|---|---|---|
| `OldTrustAgent.cfg` | 에이전트의 "끝났다"로 바로 `done` | `NoFalseDone` |
| `OldAgentCopy.cfg` | 판정기가 에이전트 사본의 `done_when`을 읽음 | `NoFalseDone`(술어를 하나 빼고 넘김) |
| `OldNoBudget.cfg` | 예산에 닿아도 걸음을 허락 | `WithinBudget` |
| `OldNoRollback.cfg` | 실패해도 되돌림을 제안하지 않음 | `FailedOffersRollback` |

모델이 다루지 않는 것: 술어가 목표를 제대로 옮겼는가(사람이 쓴 `goal`과 `done_when`의 거리. 이것이 이 형식의 가장 큰 틈이다), 승인 경계 자체(Approval 모델의 몫), 시간·토큰 예산의 측정 정확도, 여러 작업이 같은 기계를 동시에 바꾸는 경우(`audit` 술어의 `scope`로 일부만 다룬다), 판정기 구현과 모델의 대응(상태 기계는 속성 테스트가 보지만, 술어 평가와 라우터 연결은 예시 시험만 본다).
