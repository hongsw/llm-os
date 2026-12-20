# 완료 판정기 설계 (초안, 2026-12-21)

[작업 지시 형식](task-spec.ko.md)의 `done_when`, `invariants`, `budget`을 누가 언제 평가하고, 결과를 어디에 남기는지 정한다. **구현은 하지 않는다.** 이 문서는 인터페이스와 규칙만 적고, 규칙이 왜 필요한지는 TLA+ 모델 [`specs/tla/Task.tla`](../specs/tla/Task.tla)가 반례로 보인다(6절). 구현은 주인이 이 계약을 승인한 뒤 따로 연다([specs/README.md](../specs/README.md) 3절).

## 1. 원칙

1. **완료는 판정기만 말한다.** 에이전트의 "했습니다"는 판정에 쓰지 않는다. 에이전트가 하는 일은 "검사해 달라"고 넘기는 것(`hand_in`)뿐이다. M4가 승인을 대화 밖(헤더 토큰)에서만 받듯, 완료도 대화 밖에서 정한다.
2. **판정기는 봉인된 계약을 읽는다.** 지시를 발행할 때 `contract.sealed`에 든 필드를 정규 JSON으로 묶어 sha256을 남기고(`contract_sha256`), 그 사본만 평가한다. 에이전트가 자기 사본에서 술어를 빼거나 느슨하게 해도 판정은 그대로다.
3. **판정기는 에이전트 환경 밖에서 돈다.** 에이전트가 쓸 수 있는 파일·프로세스·대화 기록을 판정 근거로 쓰지 않는다. `file`·`aggregate` 술어가 읽는 파일은 판정기가 자기 작업 공간(체크아웃이나 결과 파일 사본)에서 읽는다.
4. **평가하지 못하면 거짓이다(fail closed).** 시간 초과, HTTP 오류, 파싱 실패, 포인터가 없음은 모두 `ok: false`이고 그 이유를 `observed`에 남긴다.
5. **예산에 닿으면 멈춘다.** 판정기가 걸음(도구 호출, 시간, 토큰, 시도)을 센다. 한도에 닿으면 다음 도구 호출을 허락하지 않고, 바꾼 것이 있으면 되돌린 뒤 `budget_exceeded`로 보고한다.

## 2. 무엇을 누가 언제 평가하나

| 시점 | 평가하는 것 | 결과 |
|---|---|---|
| 발행(`seal`) | 스키마 검사, 린트(아래), `contract_sha256` 계산, `at`에 `start`가 있는 불변식의 기준값(baseline) 기록 | 실패하면 지시를 받지 않는다. 에이전트는 일을 시작하지 않는다 |
| 도구 호출 직전(`step`) | `tools.allow`에 있는가, `tools.deny`의 `match`에 걸리는가, `approvals`의 `before`에 해당하는가, 예산이 남았는가 | 허락 / 승인 대기 / 거절. 거절은 그 호출만 막고, 예산 초과는 작업을 멈춘다 |
| 바꾸는 도구가 적용된 직후 | `at`에 `after_each_change`가 있는 불변식 | 하나라도 거짓이면 `invariant_broken`으로 멈추고 되돌린다 |
| 에이전트가 넘길 때(`hand_in`) | `done_when` 전부, `at`에 `before_report`가 있는 불변식 | 모두 참이면 `done`. 아니면 시도가 남았을 때 다시 계획으로, 없으면 `failed` |
| 끝(완료·실패 모두) | `at`에 `end`가 있는 불변식, 실패했으면 `rollback.verify` | 보고에 결과를 싣는다 |

**린트**(스키마로 못 적는 규칙): `source: "llmos-tools.v1"`인 도구 이름이 [도구 표](../app/priv/schemas/llmos-tools.v1.json)에 있는가. `args`가 표의 인자 스키마보다 넓지 않은가(좁히기만 허용). 표에서 `approval: admin`인 도구가 `approvals`에 없으면 판정기가 그 승인 지점을 스스로 더한다(빼는 것은 불가). `rollback.strategy: "undo_tool"`의 도구가 `allow`에 있는가. 술어 `id`가 지시 안에서 겹치지 않는가.

### 술어 종류별 평가

| `check` | 판정기가 하는 일 | llm-os 안에서 | 바깥 워커 작업에서 |
|---|---|---|---|
| `setting` | `GET /v1/llmos/status`의 `settings.<key>`를 읽어 비교. 같은 BEAM 안이면 `LlmOs.Control`을 직접 부른다 | 가능 | 대상 기계의 API로 |
| `audit` | `GET /v1/llmos/audit`(`LlmOs.Control.audit/0`)의 항목을 `scope`로 거르고 `where`를 모두 만족하는 수를 센다 | 가능 | 대상 기계의 API로 |
| `http` | 요청을 직접 보내고 상태 코드·JSON·본문을 본다 | 가능(로컬 소켓) | 가능 |
| `file` | 판정기 작업 공간의 파일. 경로가 작업 공간을 벗어나면 거짓 | **불가에 가깝다**: 이미지에 쓸 수 있는 디스크가 없다 | 가능 |
| `command` | `argv`를 셸 없이 실행하고 종료 코드·출력을 본다 | **불가**: BEAM은 외부 프로그램을 실행할 수 없다([PLAN](PLAN.md) 3절 제약 2) | 가능. 지시를 쓴 쪽(issuer)이 적은 명령만, 판정기 환경에서 |
| `aggregate` | 파일에서 표본 배열을 읽어 `fn`을 다시 계산하고 보고값과 비교. 표본 수가 `samples`와 같고 증거 배열의 각 칸이 비어 있지 않아야 참 | 위 `file`과 같음 | 가능 |

`aggregate`는 **다시 재지 않는다.** 측정은 흔들리므로(같은 커널의 첫 토큰이 공용 장비 부하만으로 2배 넘게 흔들렸다, [base-compare](base-compare.md)) 판정기가 한 번 더 재서 같은 값을 기대할 수 없다. 대신 보고한 중앙값이 기록한 표본에서 나왔는지, 실행마다 증거를 남겼는지만 본다. 표본 자체를 지어내는 것은 이것으로 막지 못한다(열린 질문, [task-spec](task-spec.ko.md) 7절).

`audit`의 `scope: "this_task"`는 판정기가 이 작업 아래에서 만든 승인 id 목록을 들고 있다가 감사 항목의 `approval` 필드와 맞춰 본다. `since_start`는 기준값을 기록한 뒤의 모든 항목이다(누가 했든).

## 3. 감사 로그와의 관계

[감사 로그](formal/approval.md)(8절)는 **기계가 실제로 한 변경**의 원본이다. 판정기는 그것을 쓰지 않고 읽기만 한다.

- 판정기의 `audit` 술어는 감사 로그를 읽는 질의다. 예시 (a)의 "이 작업의 승인으로 적용된 변경이 정확히 하나, temperature를 0.2로 바꾼 set"은 감사 로그에 대한 술어이고, `setting` 술어("지금 temperature가 0.2")와 함께 둔다. 하나는 일어난 일, 하나는 지금 상태다. 다른 대화가 사이에 같은 값을 넣었다면 `setting`만으로는 이 작업이 한 일인지 모른다.
- 판정기의 결과(술어별 `ok`, `observed`, 시각)는 감사 로그에 넣지 않는다. 감사 로그는 "바꾼 것"만 담는다는 뜻을 지키고(바뀌지 않은 시도도 넣지 않는다), 판정 기록은 작업 보고(`$defs/report`)에 둔다. 보고는 `audit_seq`로 감사 항목을 가리킨다.
- 감사 항목에 작업 id를 직접 적을지(`AuditEntry`는 `additionalProperties: true`라 v1 안에서 필드를 더할 수 있다)는 열린 질문이다. 지금 설계는 승인 id로 잇는다.
- 감사 로그는 부팅 뒤 것만 있고 1,000줄을 넘으면 오래된 것을 버린다(`dropped`). 판정기는 시작할 때 `dropped`와 마지막 `seq`를 기록하고, 끝날 때 그 사이에 버려진 줄이 있으면 `audit` 술어를 거짓으로 본다(fail closed).

## 4. claim_check와의 관계

[`LlmOs.ClaimCheck`](formal/approval.md)(8절)는 모델 **답 문장**이 "바꿨다"고 말하는지 찾고 감사 로그와 대조해 표시한다. 문장 분류기라 틀릴 수 있다(PR #42 라벨 1,004건에서 정밀도 87%, 재현율 90%, 같은 데이터로 다듬었으므로 낙관적).

| | claim_check | 작업 판정기 |
|---|---|---|
| 무엇을 보나 | 모델 답 한 개의 글 | 봉인된 술어와 기계 상태 |
| 판정 근거 | 글에서 찾은 주장 ↔ 감사 로그 | 술어 평가 결과만. 글은 읽지 않는다 |
| 틀릴 수 있나 | 예(분류기) | 술어가 틀리게 쓰였을 수는 있어도, 평가는 결정적이다 |
| 하는 일 | 표시만, 막지 않음 | 완료·실패를 정한다 |

둘은 이렇게 이어진다. 판정기가 보고를 만들 때 에이전트가 쓴 `summary`를 claim_check와 같은 방식으로 읽어, "끝났다"고 말하는데 판정이 `done`이 아니면 `claim_check: "unverified"`로 표시한다. 판정은 바뀌지 않는다. TLA+ 모델의 `ClaimsMarked`가 이 규칙이다(모델에서는 에이전트의 주장 `claimed`가 주어진 사실이고, 실제로는 분류기가 정한다. Approval 모델 7절과 같은 틈).

정리하면 claim_check는 **완료 판정이 없는 대화**를 위한 사후 표시이고, 작업 지시가 있는 곳에서는 판정기가 완료를 정하고 claim_check는 에이전트 글이 판정과 어긋나는지 표시하는 데만 쓴다.

## 5. 인터페이스 (구현 안 함)

Elixir 쪽. 이름과 모양만 정한다.

```elixir
defmodule LlmOs.Task.Judge do
  @moduledoc "작업 지시의 완료 판정기. docs/task-judge.ko.md"

  @type instruction :: map()            # llmos-task.v1.schema.json을 통과한 지시
  @type sealed :: %{id: String.t(), sha256: String.t(), contract: map(),
                    baseline: %{String.t() => term()}, started_at: integer()}
  @type result :: %{id: String.t(), ok: boolean(), observed: term(), at: integer()}
  @type event :: {:tool_call, name :: String.t(), args :: map()}
               | {:applied, audit_seq :: pos_integer()}
               | {:tokens, non_neg_integer()}
               | :hand_in
  @type decision :: :allow | {:await_approval, approval_point :: String.t()}
                  | {:deny, reason :: String.t()} | {:stop, verdict()}
  @type verdict :: :done | :failed | :budget_exceeded | :denied | :invariant_broken

  @doc "스키마 + 린트 + 봉인 + start 기준값. 실패하면 일을 시작하지 않는다."
  @callback seal(instruction) :: {:ok, sealed} | {:error, [String.t()]}

  @doc "에이전트의 걸음마다. 허락, 승인 대기, 거절, 멈춤 중 하나."
  @callback step(sealed, event) :: {decision, sealed}

  @doc "술어 하나를 평가한다. 평가하지 못하면 ok: false(fail closed)."
  @callback evaluate(sealed, predicate :: map()) :: result

  @doc "hand_in: done_when 전부와 before_report 불변식."
  @callback check(sealed) :: {:done | :retry | {:failed, verdict}, [result]}

  @doc "보고. verdict와 results는 판정기 것, summary와 agent_fields는 에이전트 것."
  @callback report(sealed, verdict, [result], agent_part :: map()) :: map()
end
```

바깥에서 부를 HTTP 경로는 **아직 OpenAPI에 넣지 않는다.** 넣으면 라우터 대조 시험(`openapi_test`)이 구현을 요구하기 때문이다. 주인이 이 초안을 승인하면 다음 계약 PR에서 다음 모양으로 제안한다.

| 경로 | 뜻 |
|---|---|
| `POST /v1/llmos/tasks` | 지시 발행(`seal`). 관리 토큰 필요. 응답에 `id`, `contract_sha256` |
| `GET /v1/llmos/tasks/{id}` | 상태(A2A·MCP 상태 이름과의 대응은 [task-spec](task-spec.ko.md) 4절)와 지금까지의 결과 |
| `POST /v1/llmos/tasks/{id}/hand_in` | 에이전트가 검사를 청한다. 본문은 `summary`와 `agent_fields`뿐. 완료를 적는 필드는 없다 |

바깥 워커 작업(예시 (c))에서는 판정기가 코디네이터 쪽에서 돈다. `worker_done`을 받으면 `check`를 돌리고, 그 결과를 워커의 보고 옆에 붙인다.

## 6. TLA+ 모델

[`specs/tla/Task.tla`](../specs/tla/Task.tla). 상태: `plan → run ⇄ await(승인 대기) → check → done`, 검사 실패이고 시도가 남으면 `plan`으로, 그 밖의 끝은 `failed`(보고 `failed`, `budget_exceeded`, `denied`, `invariant_broken`). 에이전트는 적으로 둔다. 아무 때나 "끝났다"고 말하고, 자기 사본의 술어를 빼고, 바꾸는 걸음이 불변식을 깰 수 있다.

| 불변식 | 뜻 |
|---|---|
| `NoFalseDone` | 봉인된 술어와 불변식이 모두 참이 아니면 `done` 보고는 없다 |
| `WithinBudget` | 걸음과 시도가 예산을 넘지 않는다(예산에 닿으면 멈춘다) |
| `FailedIsClean` | 실패로 끝난 작업은 바꾼 것을 되돌렸고 불변식이 다시 참이다 |
| `NoChangeWithoutApproval` | 변경 수 ≤ 승인 수(승인 하나에 변경 하나) |
| `ClaimsMarked` | 에이전트의 "끝났다"가 판정과 다르면 보고에 표시되고, 그런 것만 표시된다 |
| `ReportMatchesPhase` | 보고와 상태가 맞는다 |

`specs/tla/check.sh`가 다섯 설정을 돈다(술어 3개, 시도 2회, 걸음 예산 4). 12코어 Mac에서 `Task.cfg`는 서로 다른 상태 29,768개, 깊이 24, 위반 없음. `done`, `budget_exceeded`, `invariant_broken`, `denied`, 되돌림, 두 번째 시도의 `done`, 표시된 주장이 모두 도달 가능한지 따로 확인했다(각각을 부정한 불변식이 위반됨).

순진한 설계 넷을 켜면 각각 반례가 나온다.

| 설정 | 바꾼 것 | 깨지는 불변식 |
|---|---|---|
| `OldTrustAgent.cfg` | 에이전트의 "끝났다"로 바로 `done` | `NoFalseDone` |
| `OldAgentCopy.cfg` | 판정기가 에이전트 사본의 `done_when`을 읽음 | `NoFalseDone`(술어를 하나 빼고 넘김) |
| `OldNoBudget.cfg` | 예산에 닿아도 걸음을 허락 | `WithinBudget` |
| `OldNoRollback.cfg` | 실패해도 되돌리지 않음 | `FailedIsClean` |

모델이 다루지 않는 것: 술어가 목표를 제대로 옮겼는가(사람이 쓴 `goal`과 `done_when`의 거리. 이것이 이 형식의 가장 큰 틈이다), 승인 경계 자체(Approval 모델의 몫), 시간·토큰 예산의 측정 정확도, 여러 작업이 같은 기계를 동시에 바꾸는 경우(`audit` 술어의 `scope`로 일부만 다룬다), 판정기 구현과 모델의 대응(사람이 맞춘다).
