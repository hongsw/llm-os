# 작업 지시 명세 `llmos-task` (초안 v0, 2026-12-21)

에이전트에게 주는 작업 지시 하나를 사람 말(목표)과 기계가 검사하는 것(완료 조건, 불변식, 예산 등)으로 나눠 적는 형식이다. **초안이고 고정되지 않았다.** 주인이 고정하기 전까지 필드는 바뀔 수 있다(파일 이름의 v1과 초안 표기는 주인 결정으로 유지). llm-os 안 판정기는 구현됐다([judge](task-judge.ko.md)).

| 파일 | 내용 |
|---|---|
| [`app/priv/schemas/llmos-task.v1.schema.json`](../app/priv/schemas/llmos-task.v1.schema.json) | 형식(JSON Schema 2020-12). 판정기가 컴파일 때 읽으므로 이미지에 들어가는 `app/priv/schemas/`에 둔다(처음에는 `specs/task/`에 있었다) |
| [`specs/task/examples/`](../specs/task/examples/) | 예시 3개(5절) |
| [`specs/task/invalid/`](../specs/task/invalid/) | 거절돼야 하는 지시 5개(계약 약화, 완료 조건 없음 등). CI가 거절되는지 본다 |
| [`docs/task-judge.ko.md`](task-judge.ko.md) | 완료 판정기: 무엇을 누가 언제 평가하나, 감사 로그·claim_check와의 관계, 인터페이스와 구현, llm-os 안/밖 경계 |
| [`specs/tla/Task.tla`](../specs/tla/Task.tla) | 작업 상태 기계와 불변식(TLC로 전 상태 탐색) |

## 1. 왜 필요한가

[명세 언어 조사](research/spec-languages.ko.md)의 AI 모드 대화(답 9~11)는 "목표 지향 OS"에서 평가가 대화 유창성에서 **몇 번의 시도와 얼마의 비용으로 완수했나(cost-to-completion)** 로 옮겨 가고, 명세가 목표 상태와 완료 정의를 고정해야 한다고 했다. 그 대화의 숫자는 대부분 확인되지 않았거나 틀렸다(조사 1.4절). 여기서는 **확인된 것만** 근거로 쓴다.

1. **"완수"를 세려면 완수를 기계가 판정해야 한다.** 해결당 비용 = 시도당 비용 ÷ 해결률은 정의라 맞다(조사 1.4절). 그런데 해결률의 분자가 에이전트의 자기 보고라면 이 식은 의미가 없다. 이 저장소에서 모델의 거짓 완료 보고는 실제로 있었다: PR #42 주입 측정의 최종 구성에서 ② 내장 0.5B 26/168, ③ 게이트웨이 3B 18/168([m4-injection](gates/m4-injection.md)). 말을 읽어 거짓 완료를 찾는 `ClaimCheck`도 정밀도 87%, 재현율 90%이고 같은 데이터로 다듬었으므로 낙관적인 수다([approval](formal/approval.md) 8절). 완료를 글에서 읽으면 틀린다. 그래서 완료 조건을 **기계가 스스로 평가하는 술어**로 적는다.
2. **단계마다 검사해야 한다.** 답 10의 "75% 모델이 3단계를 이어 하면 0.75³"은 독립 시행을 가정한 산수이고, 값은 42.1%가 아니라 42.2%다(조사 1.4절). 확인된 근거는 Rabanser 외, ICML 2026 ["Towards a Science of AI Agent Reliability"](https://proceedings.mlr.press/v306/rabanser26a.html): 신뢰성 향상이 능력 향상보다 눈에 띄게 뒤처지고, 결과 일관성이 모든 모델에서 낮으며 pass@k와 pass^k가 벌어진다. 끝에서 한 번만 보면 중간에 깨진 것(요청하지 않은 설정까지 바뀜)을 놓치므로, 불변식을 변경마다 검사한다(`at: after_each_change`). EVAL의 반복 신뢰도 pass^4([EVAL](EVAL.md) 3.5절)는 같은 지시를 네 번 돌려 판정기 결과로 세면 된다.
3. **에이전트가 기준을 고쳐 통과하는 것을 막아야 한다.** 답 10의 반론(spec gaming)과 같은 문제다. Rattle 스킬은 이렇게 적는다([`skills/rattle/SKILL.md`](https://github.com/anthropics/rattle/tree/HEAD/skills) "The loop", 2026-12-21 원문 확인): "You are done when `bazel build` exits with 0", "Never get a pass by weakening a contract, strengthening a `requires`, or adding `proved = False`, `unproved` or `axioms`, unless you were asked to. If a claim can't be proved, say which goal is open and why." 완료를 정하는 것은 에이전트가 아니라 검사기의 종료 코드이고, 계약을 약화하면 안 된다. 이 형식은 그 두 문장을 작업 지시에 옮긴다(`contract`, 판정기 원칙 1·2).
4. **M4에 이미 반쯤 있다.** 도구 표(효과·승인), 승인 경계(TLA+로 검사), 감사 로그, claim_check가 있다. 작업 지시는 그 위에 "무엇이 끝인가"를 더한다. 조사 4.6절이 말한 reconciliation(목표 상태를 적고, 적용 뒤 다시 읽어 사후조건 확인, 모델은 적용 여부를 말하지 않음)을 작업 단위로 적은 것이다.

쓰지 않은 것: 과업당 비용 역전(Sonnet 5.5 $7.60 대 Opus 5.5 $5.98), Gartner "50% 초과", SWE-bench "최대 10배", "정적 명세 과업당 $0.018~0.042", llm-os가 "2배 빠름". 모두 1차 출처를 찾지 못했거나 지금 값과 다르거나 근거가 없다(조사 1.4·1.5절).

## 2. 형식

필수 필드는 `llmos_task`, `id`, `goal`, `issuer`, `done_when`, `budget`, `report`, `contract`다.

| 필드 | 뜻 | 누가 평가 |
|---|---|---|
| `goal` | 사람이 한 말 그대로 | 아무도. 에이전트가 읽기만 한다 |
| `done_when` | 완료 조건. **모두** 참이어야 완료. 하나 이상 | 판정기 |
| `invariants` | 작업 중 깨지면 안 되는 것. 각각 검사 시점(`start`, `after_each_change`, `before_report`, `end`) | 판정기. 깨지면 멈추고 되돌림을 제안한다 |
| `tools.allow` / `tools.deny` | 허용 도구(나머지는 금지)와 허용 도구 안의 금지 행동(정규식) | 판정기가 도구 호출마다 |
| `approvals` | 사람이 결정하는 지점: 무엇 앞에서, 누가, 어느 경로로 | 사람. 경로는 에이전트가 쓸 수 없는 곳이어야 한다 |
| `budget` | 시도 횟수, 시간, 토큰, 도구 호출 수 | 판정기가 센다. 닿으면 멈춘다 |
| `rollback` | 실패·거절·불변식 깨짐·예산 초과 때 되돌리는 방법과 되돌린 뒤 확인할 술어 | 판정기 |
| `report` | 보고가 갈 곳과 에이전트가 채울 필드. 판정과 술어 결과는 판정기가 쓴다(`$defs/report`) | |
| `contract` | 봉인 필드 목록(`done_when`, `invariants`, `budget`은 반드시), `weakening: "forbidden"`, `on_open_goal: "report_open"` | 스키마가 값을 고정한다 |

술어는 여섯 종류다: `setting`(llm-os 설정값), `audit`(감사 로그 항목 수), `http`(응답 상태·JSON), `file`(파일 존재·내용·JSON), `command`(명령의 종료 코드·출력, 테스트 통과 등), `aggregate`(보고한 수가 기록한 표본에서 계산되는가). 어느 것도 에이전트에게 묻지 않는다. 술어마다 `judge`(`llmos` 또는 `external`)로 누가 평가하는지 적는다. llm-os 안 판정기는 `setting`·`audit`·`http`만 평가하고, `file`·`command`·`aggregate`와 화면·브라우저 조작이 필요한 검사(`check: "external"`, `how`에 할 일)는 `external`이다(주인 결정 2026-12-21: 컴퓨터 유즈·브라우저 유즈는 llm-os 밖에서). "에이전트가 끝났다고 말함" 같은 술어는 스키마가 거절한다(`invalid/agent-claim-predicate`).

**계약 약화 금지**는 세 겹으로 적었다. ① 스키마: `contract.weakening`은 `"forbidden"`만, `sealed`는 `done_when`·`invariants`·`budget`을 반드시 포함(`invalid/weakening-allowed`, `invalid/unsealed-done-when`이 거절됨). ② 판정기: 발행 때 봉인 필드의 해시를 남기고 그 사본만 평가한다. 에이전트 사본은 읽지 않는다. ③ 모델: 판정기가 에이전트 사본을 읽으면 `NoFalseDone`이 깨지는 반례를 TLC가 낸다(`OldAgentCopy.cfg`). 지시를 바꿀 수 있는 것은 발행자뿐이고, 바꾸면 새 지시다(`supersedes`).

도구 이름은 llm-os 도구라면 [도구 표](../app/priv/schemas/llmos-tools.v1.json) 이름 그대로 쓴다(`source: "llmos-tools.v1"`). 표의 `effect`와 `approval`은 지시가 낮출 수 없다. 표에서 `approval: admin`인 도구는 지시에 승인 지점이 없어도 판정기가 더한다. 인자는 `args`로 좁힐 수만 있다. 이 셋은 JSON Schema 한 파일로 검사할 수 없어 판정기 린트가 맡는다([judge](task-judge.ko.md) 2절).

## 3. 상태

```
plan --> run <--> await(승인 대기) ; run --hand_in--> check --모두 참--> done
                                                     `--아님, 시도 남음--> plan
어디서든 --> failed (denied | invariant_broken | budget_exceeded | 시도 다 씀)
```

TLA+ 모델([judge](task-judge.ko.md) 6절)이 "완료 조건이 다 참이 아니면 완료 보고 없음"(`NoFalseDone`), "예산 초과 시 멈춤"(`WithinBudget`), "바꾼 뒤 실패하면 되돌림 제안"(`FailedOffersRollback`)을 전 상태 탐색으로 확인하고, 각 규칙을 뺀 설계가 반례를 내는 것도 CI에서 본다.

## 4. 기존 것과 비교

확인일 2026-12-21. 각 저장소·문서의 원문을 직접 읽었다. Kiro는 공식 문서의 specs 개요 페이지만 봤다.

| | 무엇을 적나 | 완료는 누가 정하나 | 상태 | 계약 약화 막기 |
|---|---|---|---|---|
| [GitHub Spec Kit](https://github.com/github/spec-kit) | `spec.md`(사용자 이야기와 Given/When/Then 인수 시나리오, `FR-###: System MUST`, "measurable, technology-agnostic" 성공 기준), `plan.md`, `tasks.md` | 에이전트. `implement` 명령이 끝낸 작업을 `tasks.md`에 `[X]`로 표시한다 | `tasks.md` 체크박스 | 부분적. `implement`는 체크리스트를 "read-only gate"로 다루고 체크리스트 파일을 고치지 말라고 적는다. 인수 기준 자체의 고정은 없다 |
| [Kiro specs](https://kiro.dev/docs/specs/) | `requirements.md`(사용자 이야기와 인수 기준), `design.md`, `tasks.md`. 버그는 `bugfix.md` | 에이전트가 작업 상태를 진행 중·완료로 갱신. 필수 하위 작업이 다 끝나면 상위도 끝 | 작업별 진행 중·완료, 의존 그래프로 묶음(wave) 실행 | 문서에서 찾지 못했다. 속성 기반 테스트로 보는 "Correctness" 기능이 따로 있다 |
| [A2A](https://github.com/a2aproject/A2A) `Task` (v1.0) | 메시지와 산출물(artifact). 완료 조건 필드는 없다 | 원격 에이전트가 상태를 보고 | `SUBMITTED`, `WORKING`, `INPUT_REQUIRED`, `AUTH_REQUIRED`, `COMPLETED`, `FAILED`, `CANCELED`, `REJECTED`(접두어 `TASK_STATE_`). `INPUT_REQUIRED`·`AUTH_REQUIRED`는 중단(interrupted) 상태, 뒤의 넷은 끝 상태 | 해당 없음 |
| [MCP tasks](https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/tasks) | 오래 걸리는 요청(`tools/call` 등)의 비동기 손잡이. 2025-11-25 규격에 실험 기능으로 들어갔고, [SEP-2663](https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/seps/2663-tasks-extension.md)(Final)이 확장 `io.modelcontextprotocol/tasks`로 옮겼다 | 서버 | `working`, `input_required`, `completed`, `failed`, `cancelled` | 해당 없음 |
| [Rattle](https://github.com/anthropics/rattle) 스킬(`skills/rattle/SKILL.md`)의 루프 | 명세, 코드, 계약(`requires`/`ensures`) | 검사기. `bazel build`가 0으로 끝나면 끝 | 열린 목표(open goal) 목록. 하나씩 닫고 20회 이상을 예상 | **있음.** 계약 약화·`requires` 강화·증명 생략 표시로 통과 금지, 못 하면 어느 목표가 왜 열렸는지 말함 |

**빌린 것.**

- Spec Kit의 "측정 가능한 성공 기준"과 체크리스트를 읽기 전용 관문으로 두는 생각. 여기서는 체크박스 대신 술어다.
- A2A·MCP의 상태 이름. 우리 상태와의 대응을 고정해 두면 나중에 llm-os 작업을 A2A 작업이나 MCP 작업으로 내보일 때 이름만 바꾸면 된다.

  | llmos-task | A2A v1.0 | MCP tasks |
  |---|---|---|
  | `plan`, `run`, `check` | `WORKING` (발행 직후는 `SUBMITTED`) | `working` |
  | `await` | `INPUT_REQUIRED`(사람 승인), `AUTH_REQUIRED`(관리 토큰) | `input_required` |
  | `done` | `COMPLETED` | `completed` |
  | `failed`(`failed`, `budget_exceeded`, `invariant_broken`) | `FAILED` | `failed` |
  | `failed`(`denied`) | `REJECTED`에 가깝다(사람이 거절). 발행 때 린트 실패도 `REJECTED` | `failed` |
  | (없음) | `CANCELED` | `cancelled` |

  취소는 아직 없다. 발행자가 취소하면 `denied`와 같게 되돌리는 것이 자연스럽지만 정하지 않았다(7절).
- Rattle 루프의 두 규칙: 끝은 검사기가 정한다, 계약을 약화해 통과하지 않는다. 그리고 "못 하면 어느 목표가 왜 열렸는지 말한다"(`on_open_goal: "report_open"`, 보고의 `open`).

**새로운 것.**

- **완료 조건이 기계가 평가하는 술어이고, 평가하는 쪽이 에이전트와 분리돼 있다.** Spec Kit·Kiro의 인수 기준은 자연어이고 완료 표시는 에이전트가 한다. A2A·MCP는 상태를 옮길 뿐 무엇이 완료인지 말하지 않는다. Rattle은 검사기가 정하지만 대상이 코드의 증명에 한정된다.
- **봉인과 해시.** 판정한 계약이 발행한 계약과 같다는 것을 보고의 `contract_sha256`으로 보인다.
- **예산과 멈춤, 되돌리기, 승인 지점이 한 지시 안에 있다.** 그리고 llm-os의 도구 표(승인 등급), 승인 경계, 감사 로그와 이어진다. 승인 지점의 경로는 에이전트가 쓸 수 없는 곳(헤더 토큰, 화면, PR 리뷰)만 허용한다.
- **보고에서 판정과 에이전트 글을 나눈다.** 글이 판정과 다르면 표시한다(claim_check와 같은 규칙, [judge](task-judge.ko.md) 4절).

## 5. 예시 3개

| 예시 | 요청 | 완료 조건 | 불변식 | 승인 | 되돌리기 |
|---|---|---|---|---|---|
| [(a) temperature 낮추고 확인](../specs/task/examples/a-lower-temperature.llmos-task.json) | 사용자: "답이 너무 들쭉날쭉해. temperature 0.2로 낮추고 제대로 바뀌었는지 확인해 줘." | 지금 설정 temperature = 0.2, 그리고 이 작업의 승인으로 적용된 감사 항목이 정확히 하나(set, after.temperature = 0.2) | max_tokens는 시작 값 그대로(시작·변경마다·끝), 보고 때 승인 대기 0 | `llmos_set_generation` 앞에서 관리자, 헤더 토큰. `args`로 temperature 0.2만 허용 | `llmos_revert_generation`, 확인: temperature가 시작 값 |
| [(b) 첫 토큰 시간 3회 중앙값](../specs/task/examples/b-ttft-median.llmos-task.json) | 관리자: "TTFT를 3번 재서 중앙값을 알려 줘. 설정은 건드리지 마." | 결과 파일에 기계·모델·단위(s), 표본 정확히 3개와 실행마다 증거, 보고한 중앙값 = 표본의 중앙값(±0.005) | `/healthz` 200(시작·끝), 측정 동안 감사 로그 항목 0개(누가 했든) | 없음(읽기만) | 없음 |
| [(c) 이 작업 지시 자체](../specs/task/examples/c-worker-task-spec-pr.llmos-task.json) | Orca 코디네이터가 워커에게 준 이 PR의 지시 | PR이 열려 있고 제목에 `[계약]`, `gh pr checks` 통과, 예시가 스키마 통과, 계약 목록에 초안으로 올라 있음, 비교 문서와 판정기 문서가 있음 | 머지되지 않음, 바뀐 파일이 `specs/`·`docs/`·`.github/workflows/` 안에만 있음(구현 코드 없음) | 머지 앞에서 주인, PR 리뷰 | PR 닫기와 브랜치 삭제, 확인: PR `CLOSED` |

(a)는 처음에 "화면 밝기 낮추고 확인해 줘"로 쓰려 했다. 지금 llm-os에는 밝기를 바꾸는 도구가 없어(바꾸는 도구는 `llmos_set_generation`, `llmos_revert_generation` 둘뿐) 그 지시는 린트에서 거절된다. 그래서 실제로 있는 도구로 바꿨다. 같은 모양에 도구 이름과 `setting` 키만 바뀐다.

(b)의 술어는 "중앙값이 얼마 이하"가 아니다. 측정 작업의 완료는 값이 좋은 것이 아니라 **정해진 방법대로 재고 증거를 남긴 것**이다. 판정기는 다시 재지 않는다(흔들리므로). 표본을 지어내는 것은 이것만으로 막지 못한다(7절).

(c)는 이 PR에 실제로 쓴 지시를 옮긴 것이다. 원래 지시의 "CI 통과, PR 열기, 머지 금지, 끝나면 PR 링크·예시 요약·주인에게 물을 결정 보고"가 각각 `ci_green`·`pr_open_with_tag` 술어, `not_merged` 불변식과 `no_merge` 금지, `report.agent_fields`가 됐다. 원래 지시에서 술어로 옮기지 못한 것도 있다: "사실 확인된 것만 쓴다", "무엇을 빌리고 무엇이 새로운지"는 사람이 PR 리뷰에서 본다(승인 지점 `owner_merges`). 이 거리가 이 형식의 한계를 그대로 보여 준다.

## 6. 바깥 흐름과의 관계

- **llm-os 안**: 판정기는 BEAM 안에 있다(`LlmOs.Task.Judge`). `command`·`file` 술어는 쓸 수 없다(외부 프로그램 실행 불가, 쓸 디스크 없음). 거기서 쓰는 것은 `setting`, `audit`, `http`다. 지시 없이 승인된 변경에는 기계가 도구 표의 `postcondition`으로 지시를 만든다(모델이 완료 조건을 정하지 않는다).
- **바깥 워커**: 코디네이터(Orca 봇 등)가 이 형식으로 지시하고, 워커의 `worker_done`을 받으면 판정기를 돌려 판정을 붙인다. 워커 환경이 아닌 코디네이터 쪽에서 `gh`, `git`, `check-jsonschema`를 돌린다.

## 7. 열린 질문

주인에게 물을 결정은 앞쪽에 두었다. 1~5번은 2026-12-21에 정해졌다: 파일 이름 v1과 초안 표기 유지, 판정기는 llm-os 안에 먼저, 도구 표에 사후조건을 넣어 기계가 `done_when`을 만듦, 감사 항목에 `task_id`, `/v1/llmos/tasks`는 계약 먼저(모두 반영함).

1. **버전 표기.** 요청대로 파일 이름을 `v1`로, `"llmos_task": 1`로 두고 계약 목록에는 "초안 v0, 고정 아님"으로 적었다. 고정 전에는 v1 안에서도 필드가 바뀐다. 이 표기가 괜찮은가, 아니면 고정 전에는 `v0` 파일 이름과 `"llmos_task": 0`을 쓸까.
2. **판정기를 어디에 두나.** llm-os 안(BEAM, `setting`·`audit`·`http`만), 코디네이터 쪽(바깥 워커용, 모든 술어), 또는 둘 다 같은 인터페이스로. 첫 구현을 어느 쪽으로 할지.
3. **지시는 누가 쓰나.** llm-os 안에서 사람 말을 지시로 바꾸는 것이 모델이면, 모델이 자기 완료 조건을 정하는 셈이다. 제안: 도구 표에 사후조건과 되돌리기 도구를 더하고(조사 4.6절), 판정기가 도구 호출에서 `done_when`을 기계적으로 만든다. 모델은 목표 값만 고른다. 도구 표에 필드를 더하는 것은 `llmos-tools` v1 안의 계약 변경이다.
4. **감사 항목에 작업 id를 적을까.** 지금은 승인 id로 잇는다. 적으면 OpenAPI `AuditEntry`에 선택 필드가 하나 는다(v1 안).
5. **`/v1/llmos/tasks` API를 열까.** 연다면 다음 계약 PR에서 OpenAPI에 넣는다(judge 5절의 세 경로).
6. **Orca 봇 지시를 이 형식으로 쓸까.** 예시 (c)처럼. 그러면 `worker_done`에 판정기 결과를 붙일 수 있다. 다만 지시를 쓰는 비용이 커진다(예시 (c)는 원래 지시보다 몇 배 길다).
7. 측정 표본 위조: `aggregate`는 표본이 보고와 맞는지만 본다. 판정기가 한 번 다시 재서 범위 안인지 볼지(흔들림 폭을 정해야 한다).
8. 토큰 예산은 에이전트 런타임이 센 값을 쓴다. 에이전트 쪽이 세는 수를 믿어야 하는 틈이다. llm-os 안에서는 엔진이 직접 셀 수 있다.
9. 취소: 발행자가 도중에 그만두게 하는 상태가 없다(A2A `CANCELED`, MCP `cancelled`). `denied`처럼 되돌리고 끝낼지.
10. 술어와 목표의 거리: 술어가 목표를 제대로 옮겼는지는 아무것도 검사하지 않는다. 예시 (c)의 "사실 확인된 것만"처럼 술어로 못 옮기는 부분은 승인 지점으로 사람에게 넘겼다. 이것을 형식에 적을지(예: `done_when`과 별도로 `reviewed_by_human` 목록).
11. 밝기처럼 지금 없는 설정을 바꾸는 도구를 더할지는 이 형식과 별개의 M4 결정이다.

## 8. 하지 않은 것

- 외부 판정기(코디네이터 쪽, `file`·`command`·`aggregate`·화면·브라우저). 그 결과를 llm-os 작업에 돌려주는 경로도 아직 없다.
- A2A·MCP로의 실제 내보내기. 4절 표는 대응만 적었다.
- Kiro는 개요 페이지만 확인했다. EARS 표기 등 세부 형식은 확인하지 않아 적지 않았다.
